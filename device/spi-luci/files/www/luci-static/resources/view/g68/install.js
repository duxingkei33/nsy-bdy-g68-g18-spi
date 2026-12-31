'use strict';
'require view';
'require fs';
'require ui';
'require poll';

var EXEC = '/usr/sbin/g68-install';

// build-luci.sh 会把这两个占位符换成真值（v0.6.6 起）。
// 用途：浏览器可能缓存了**旧版 install.js**（上游的 luci.js?v= 里没有我们的版本号时，
// 每版 URL 完全一样 → 页面行为永远停在第一次打开的那一版）。加载后用它们和
// /etc/g68-release 里的 build 比一下，不一致就在页面上红字提示"请 Ctrl+Shift+R 硬刷新"。
var VIEW_VERSION = '@VERSION@';
var VIEW_BUILD = '@BUILD@';

function parseJSON(s, dflt) {
	try { return JSON.parse(s); } catch (e) { return dflt; }
}

function errText(e) {
	return (e && e.message) ? e.message : String(e);
}

// 页面 JS 自带的 build 与系统 /etc/g68-release 的 build 不一致 → 基本就是浏览器缓存了旧 JS。
// 占位符（@BUILD@，开发态没替换）或读不到 build 时一律不算不一致。
function vmBuildMismatch(viewBuild, sysBuild) {
	if (!viewBuild || viewBuild.charAt(0) === '@') return false;
	if (!sysBuild) return false;
	return viewBuild !== sysBuild;
}

// v0.6.4：**每一次** rpcd 调用都套前端超时。
//
// 为什么必须这么做（真机上踩过）：rpcd 的 file.exec 默认要等 120 秒才超时（到点 SIGKILL），
// 页面在那之前只能转圈；更要命的是挂住的 XHR 会占掉浏览器「每主机 6 条连接」的额度，
// 攒够 6 条以后连 CSS/JS/别的 rpcd 请求都排队 → 点一下就一直 "Loading view…"。
// 现在每个调用最多等 ms 毫秒，超时就 reject 成普通错误：页面永远画得出来，
// 诊断区里写明是哪个命令超时，用户点「重新扫描」重试即可。
function execT(args, ms) {
	var limit = ms || 15000;
	var timer = new Promise(function(resolve, reject) {
		setTimeout(function() {
			reject(new Error('g68-install ' + args.join(' ') + ' 超过 ' +
				Math.round(limit / 1000) + ' 秒没返回'));
		}, limit);
	});
	return Promise.race([ fs.exec(EXEC, args), timer ]);
}

// v0.6.13：inode_size（-I）预设 + 每个值到底什么意思（真机反馈：只给一个数字框，
//   不知道该填多少；用户要求「可选 + 可编辑 + 选到就出提示」）。
//   mke2fs 只接受 128~4096 的 2 的幂；后端同时按 -i = -I×64 放大 inode 间隔，
//   所以 inode 表恒为分区大小的 1/64（≈1.6%）—— -I 的代价不是空间，而是 inode 个数。
var INODE_PRESETS = [
	{ v: 256, t: '256 · 默认（普通数据盘 / 共享文件推荐）' },
	{ v: 512, t: '512 · 扩展属性较多（ACL / SELinux）' },
	{ v: 1024, t: '1024 · 扩展属性更多（少见）' },
	{ v: 2048, t: '2048 · 过渡值（很少用）' },
	{ v: 4096, t: '4096 · Docker / overlay2 推荐' },
	{ v: 128, t: '128 · ⚠ 不推荐（老式小 inode）' }
];
var INODE_HINT = {
	128: '⚠ 不推荐：老 ext2/ext3 尺寸的 inode，时间戳只能到秒，扩展属性空间最小。',
	256: '普通数据盘推荐（也是 mke2fs 的默认值）：inode 最多，能放很多小文件。',
	512: '需要较多扩展属性（ACL / SELinux 标签）时用。',
	1024: '扩展属性空间更大，xattr 很多的场景用（少见）。',
	2048: '过渡值，实际很少用。',
	4096: 'Docker / overlay2 推荐：每个 inode 4 KiB，trusted.overlay.* 等 xattr 空间最大；' +
		'代价是 inode 个数只有 -I 256 的 1/16（Docker 数据根本身够用）。'
};
function fmtNum(n) {
	return String(n).replace(/\B(?=(\d{3})+(?!\d))/g, ',');
}
function inodeNote(sizeMb, inode) {
	var n = parseInt(inode, 10), s = parseInt(sizeMb, 10);
	var txt = INODE_HINT[n] || '非预设值：mke2fs 只接受 128~4096 的 2 的幂（128/256/512/1024/2048/4096）。';
	if (s > 0 && n >= 128 && n <= 4096) {
		var cnt = Math.floor(s * 1048576 / (n * 64));
		txt += '　按 ' + s + ' MiB 算：约 ' + fmtNum(cnt) + ' 个 inode，inode 表约 ' +
			fmtNum(Math.round(s / 64)) + ' MiB（分区的 1.6%，与 -I 无关）。';
	}
	return txt;
}

// 日志里的心跳行（device/spi-common/installer.sh beat_run）：
//   ⏳ mke2fs 格式化 /dev/nvme0n1p4：已跑 12 秒（该盘已写 12288 MiB）—— 仍在进行，别断电
// 取最后一条 → 页面就能显示「已跑 N 秒」，让人看出后台还活着（真机反馈：卡在 66% 一动不动）。
function beatInfo(log) {
	var re = /⏳[^：\n]*：已跑 (\d+) 秒（该盘已写 (\d+) MiB）/g;
	var m, last = null;
	while ((m = re.exec(log || '')) !== null)
		last = { sec: parseInt(m[1], 10), mib: parseInt(m[2], 10) };
	return last;
}

// meta: { disks: [], status: {}, images: [], imgNote: '', imgScanning: false }
return view.extend({
	disks: [],
	images: [],
	status: {},
	imgNote: null,
	imgScanning: false,
	pollBusy: false,
	diagMsg: '',
	sel: null,
	srcInput: null,
	srcNote: null,
	imgSelect: null,
	diskBox: null,
	spaceBox: null,
	spaceMap: {},
	// v0.6.9 分区管理表单值：OVN 新大小 / 新分区大小 / inode_size(-I) / 卷标
	ovnVal: null,
	partVal: '',
	inodeVal: '4096',
	labelVal: 'g68data',
	lastRunning: false,
	lastOp: '',
	// v0.6.11：list 失败原因 + 上次 reread all 的返回（页面照实报，不再拿「0 块磁盘」糊人）
	listErr: '',
	rereadInfo: null,
	// v0.6.8：写镜像完 → 自动扩容「排队/进行中」标记。为 true 时**绝不**渲染
	// 「重启进入新系统」按钮（真机反馈：扩容要跑 e2fsck + resize2fs，需要时间，
	// 用户等不及差点点了重启）。扩容成功后才放行，并把按钮文字改成「扩容已完成」。
	growPending: false,
	growDone: false,
	// v0.6.12：新建/删除分区也排队（页面横幅 + 不给重启按钮）
	partPending: false,
	statusBox: null,
	diagBox: null,
	titleEl: null,

	// v0.6.3：load() 里**不再** await 'images' —— 那一步要 mount U 盘 + 扫盘，
	// U 盘文件多时几十秒，rpcd 的 file.exec 默认 120s 一到就 kill 掉进程，
	// 于是整页空白两分钟、最后还显示"没扫到本地镜像"（v0.6.2 真机 bug）。
	// v0.6.4：再套 8 秒上限 —— 就算板上 rpcd 卡住（比如某个 exec 挂在 D 状态），
	// 页面也在 8 秒内画出来，不会一直 "Loading view…"。
	load: function() {
		var self = this;
		// v0.6.11：list 失败/超时**不能**当成「0 块磁盘」显示（真机就踩过：后端每块盘都在重读分区表，
		// 8 秒超时 → catch 成 [] → 页面写「已重新扫描：0 块磁盘」，看着像盘全没了）。
		// 这里把失败原因记下来，renderDisks/handleRefresh 照实说「列表没读出来」。
		self.listErr = '';
		return Promise.all([
			execT([ 'list' ], 12000)
				.then(function(r) {
					var d = parseJSON(r.stdout, null);
					if (!Array.isArray(d)) {
						self.listErr = 'g68-install list 返回的不是合法 JSON';
						return [];
					}
					return d;
				})
				.catch(function(e) { self.listErr = errText(e); return []; }),
			execT([ 'status' ], 12000)
				.then(function(r) { return parseJSON(r.stdout, {}); })
				.catch(function() { return {}; })
		]);
	},

	render: function(data) {
		var self = this;
		this.disks = (data && data[0]) || [];
		this.status = (data && data[1]) || {};
		this.sel = null;
		this.imgScanning = false;
		this.pollBusy = false;
		this.diagMsg = '';

		this.diskBox = E('div', {});
		// v0.6.7：未分配空间检测 + 一键扩容（只把最后一个分区扩到最大；Docker 分区用户自己进系统里搞）
		this.spaceBox = E('div', { 'style': 'margin:.5em 0 .2em 0' });
		this.spaceMap = {};
		this.lastRunning = false;
		this.lastOp = '';
		this.growPending = false;
		this.growDone = false;
		this.ovnVal = null;
		this.partVal = '';
		this.inodeVal = '4096';
		this.labelVal = 'g68data';
		this.statusBox = E('div', {});
		// 诊断区：把"哪一步慢/卡/失败"直接写在页面上（不用开着 F12 才看得到）
		this.diagBox = E('div', {
			'style': 'font-size:.9em; opacity:.85; margin:.3em 0 .8em 0; line-height:1.6; ' +
				'white-space:pre-wrap; font-family:monospace'
		}, '');
		this.titleEl = E('h2', {}, '系统安装 · G68 应急系统');

		// 唯一来源：镜像地址（http:// 链接 或 本地文件全路径）。
		// 下拉框选中、手打路径、写盘全走这一个输入框（v0.6.5）。
		this.srcInput = E('input', {
			'type': 'text', 'class': 'cbi-input-text',
			'style': 'width:60%; min-width:22em',
			'placeholder': 'http://192.168.1.10/openwrt-24.10-rockchip-armv8.img.gz   或   /mnt/0/openwrt-24.10-rockchip-armv8.img.gz',
			// 手打完本地全路径 → 失焦就探一下在不在（不阻塞：超时 5 秒当"查不到"）
			'blur': function() { self.probePath(); }
		});
		this.srcNote = E('span', { 'style': 'margin-left:.6em; opacity:.8' }, '');

		this.imgSelect = E('select', {
			'class': 'cbi-input-select',
			// 下拉框选了 → 自动同步到上面那个「镜像地址」输入框（v0.6.5 的回路）
			'change': function(ev) {
				var el = (ev && ev.target) ? ev.target : self.imgSelect;
				var v = (el && el.value || '').trim();
				if (v && self.srcInput) {
					self.srcInput.value = v;
					self.probePath();
				}
			}
		});
		this.imgSelect.appendChild(E('option', { 'value': '' }, '正在扫描 U 盘…'));
		this.imgNote = E('span', { 'style': 'margin-left:.6em; opacity:.8' }, '');

		var out = E('div', { 'class': 'cbi-map' }, [
			this.titleEl,
			E('div', { 'class': 'cbi-map-descr' },
				'把本应急系统装到 U 盘 / NVMe / eMMC，装完 U-Boot 会按 usb → mmc0 → nvme 自动从盘上引导；' +
				'也可以把现成的 .img（OpenWrt / iStoreOS 类）整盘写进去。'),
			E('div', { 'class': 'alert-message warning' },
				'⚠ 安装会整盘擦除所选磁盘，数据不可恢复。必须点「确认擦除…」才会真的动盘。'),

			E('h3', {}, '第 1 步 · 选目标磁盘'),
			this.diskBox,
			this.spaceBox,
			E('p', {}, E('button', {
				'class': 'cbi-button cbi-button-neutral',
				'click': ui.createHandlerFn(this, 'handleRefresh')
			}, '重新扫描磁盘 + 镜像')),

			E('h3', {}, '第 2 步 · 安装本应急系统'),
			E('p', {},
				'GPT 分区（p1 256 MiB /boot + p2 剩余容量 /），ext4，内核与 dtb 从 SPI flash 的 FIT 里按偏移取；' +
				'写 fstab + extlinux.conf。SPI 里的系统不动，留作兜底。'),
			E('p', {}, E('button', {
				'class': 'cbi-button cbi-button-action important',
				'click': ui.createHandlerFn(this, 'handleInstall')
			}, '安装到选中磁盘…')),

			E('h3', {}, '或者 · 写入现成系统镜像'),
			E('div', { 'class': 'cbi-map-descr' },
				'整盘 dd 写进去（不做分区/格式化/引导配置，镜像本身得自带引导）。' +
				'下面这一个输入框就是**唯一的镜像来源**：填 http:// 链接（板子没有 TLS 库，只能是 http），' +
				'或直接手打本地文件的全路径（例如 /mnt/0/openwrt.img.gz）。'),
			E('p', {}, [ E('label', {}, '镜像地址：'), this.srcInput, this.srcNote ]),
			E('p', {}, [ E('label', {}, '或从扫到的本地镜像里选：'), this.imgSelect, this.imgNote ]),
			E('div', { 'class': 'cbi-map-descr', 'style': 'margin:-.3em 0 .6em 0' },
				'选了下拉框会自动把它的路径填进上面的「镜像地址」；反过来你在地址栏手打本地全路径也直接生效' +
				'（失焦会核对文件在不在、多大）。点「把镜像写到选中磁盘…」时**只读地址栏那一格**。'),
			E('p', {}, [
				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'click': ui.createHandlerFn(this, function() {
						ui.addNotification(null, E('p', {}, '正在重新扫描 U 盘…'), 'info');
						return this.scanImages(false);
					})
				}, '重新扫描镜像'),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'click': ui.createHandlerFn(this, function() {
						ui.addNotification(null, E('p', {}, '正在深扫（3 层）…'), 'info');
						return this.scanImages(true);
					})
				}, '深扫 3 层')
			]),
			E('div', { 'style': 'font-size:.92em; opacity:.85; margin:-.4em 0 .8em 0; line-height:1.6' },
				'U 盘里放什么：整盘镜像文件，扩展名 `.img` 或 `.gz`（`.img.gz` 也可以；大小写都认，' +
				'`IMG.GZ` 这类大写名也扫得到）。**默认只扫 U 盘根目录**（秒出，最多等 8 秒），' +
				'放在子目录里的要点「深扫 3 层」。'
				+ '\n先扫**已经挂好**的目录（自己 mount 的 /mnt/0、上次扫过留下的 /mnt/mediaN）：这种是秒回、'
				+ '完全不碰盘；一个镜像都没扫到才去只读挂 U 盘分区（/mnt/media*，每个分区最多等 5 秒）。'
				+ '\n本页只**读**不写 U 盘 —— 插上 U 盘后点「重新扫描镜像」即可，' +
				'**不用刷新整个页面**（页面不会卡住，扫描在后台做，扫到什么就立刻列出来）。'
				+ '\n压缩包会边解压边写盘，不用手工解压。'
				+ '\n**本地文件会先整份拷到内存 /tmp 再写盘**（/tmp 是内存盘，镜像太大时会提示放不下）'
				+ '—— 所以就算你把装着镜像的那块 U 盘自己选成目标盘，也不会边读边写把自己写坏。'
				+ '\n注意：板子只有 http，网上的地址请填 http:// 开头（https 会失败）。'),
			E('p', {}, E('button', {
				'class': 'cbi-button cbi-button-action',
				'click': ui.createHandlerFn(this, 'handleImage')
			}, '把镜像写到选中磁盘…')),

			E('h3', {}, '进度 / 日志'),
			// v0.6.7：把「写盘那一段会像卡住」直接写在页面上（用户反馈最多的疑惑）
			E('div', { 'class': 'alert-message warning', 'style': 'font-size:.92em' }, [
				'⚠ 真正写盘（dd）那一段会停在 100% 不动、日志也不动 —— 这是正常的，不是卡死：'
				+ '解压后 ~600 MB 约 30 秒~2 分钟（U 盘 15~30 MB/s），1.6 GB 约 2~5 分钟，之后 sync 再 5~30 秒。',
				E('strong', {}, '不要断电、不要拔盘'),
				'；跑完会变成「上次执行：完成」+「重启进入新系统」按钮。'
				+ '还在写的话串口里 ps | grep dd / g68-install status 能看出来。'
			]),
			this.statusBox,
			this.diagBox,

			// v0.6.13：重启按钮挪到页面最底部，而且**一直在**（真机反馈：分区跑完、
			//   或者上一次操作没成功，上面那个按钮就消失了，找不着）。忙的时候按钮在但
			//   灰掉并写明原因，跑完自动变回可点 —— 位置固定，不用到处找。
			E('h3', {}, '第 3 步 · 收尾'),
			E('div', { 'class': 'cbi-map-descr' },
				'写镜像 / 扩容 / 新建分区**都不会自动重启**。看到上面「上次执行：完成」后，再点下面的按钮重启。'),
			E('p', {}, [ this.rebootBtn = E('button', {
				'class': 'cbi-button cbi-button-action important',
				'click': ui.createHandlerFn(this, 'handleReboot')
			}) ]),
			this.rebootNote = E('div', { 'style': 'opacity:.85; font-size:.92em' }, '')
		]);

		// v0.6.13：进度条「还在动」的斜纹动画（真机反馈：卡在 66% 一动不动，看不出是死机还是跑完）
		out.appendChild(E('style', {}, '@keyframes g68stripes { from { background-position: 0 0 } to { background-position: 32px 0 } }' +
			'.g68fill { background-image: linear-gradient(45deg, rgba(255,255,255,.3) 25%, rgba(255,255,255,0) 25%,' +
			' rgba(255,255,255,0) 50%, rgba(255,255,255,.3) 50%, rgba(255,255,255,.3) 75%, rgba(255,255,255,0) 75%);' +
			' background-size: 32px 32px; animation: g68stripes .9s linear infinite; }'));

		this.renderDisks();
		this.detectAllSpaces();          // v0.6.7：开页面就报「哪块盘还有未分配空间」
		this.renderStatus();
		this.readVersion();
		poll.add(L.bind(this.pollStatus, this), 3);
		// 先拿上次的缓存秒填下拉框，再后台重扫一遍。两步都不 await，页面立刻可用。
		this.loadCachedImages().then(function() { return this.scanImages(false); }.bind(this));
		return out;
	},

	// 诊断区：把「哪一步慢/超时/失败」写在页面上，省得用户开 F12
	setDiag: function(text) {
		if (!text || text === this.diagMsg) return;
		this.diagMsg = text;
		if (this.diagBox) this.diagBox.textContent = text;
	},

	// 标题上带版本号 + build（来自 /etc/g68-release），出问题时一眼知道刷的是哪一版
	readVersion: function() {
		var self = this;
		Promise.race([
			fs.read('/etc/g68-release'),
			new Promise(function(resolve) { setTimeout(function() { resolve(''); }, 4000); })
		]).then(function(s) {
			var v = /(^|\n)version=([^\n]+)/.exec(s || '');
			var b = /(^|\n)build=([^\n]+)/.exec(s || '');
			if (self.titleEl && (v || b)) {
				self.titleEl.textContent = '系统安装 · G68 应急系统' +
					(v ? ' v' + v[2].trim() : '') + (b ? ' · build ' + b[2].trim() : '');
			}
			// 浏览器缓存了旧 JS？（页面带的 build ≠ 系统里的 build）
			var sysBuild = b ? b[2].trim() : '';
			if (vmBuildMismatch(VIEW_BUILD, sysBuild)) {
				self.setDiag('⚠ 这个页面的 JS 是旧缓存（页面 build ' + VIEW_BUILD +
					' ≠ 系统 build ' + sysBuild + '）—— 请按 Ctrl+Shift+R 硬刷新；' +
					'下面的扫描/烧录仍是旧逻辑，可能扫不到镜像。');
				if (ui.addNotification)
					ui.addNotification(null, E('p', {},
						'页面 JS 是旧缓存（' + VIEW_BUILD + ' ≠ ' + sysBuild + '），请 Ctrl+Shift+R 硬刷新'),
						'warning');
			}
		}).catch(function() { /* 读不到版本不影响页面 */ });
	},

	// ---------- 本地镜像扫描（v0.6.3：不阻塞页面；v0.6.4：全部带前端超时） ----------
	setImgNote: function(text) {
		if (this.imgNote) this.imgNote.textContent = text || '';
	},

	applyImages: function(d, fromCache) {
		// 兼容老后端的输出形状（v0.6.2 是裸数组）—— 页面被缓存成旧 JS 时至少还能列出镜像
		var items = (d && d.items) || (Array.isArray(d) ? d : []) || [];
		this.images = items;
		if (!this.imgSelect) return;
		while (this.imgSelect.firstChild)
			this.imgSelect.removeChild(this.imgSelect.firstChild);

		if (!items.length) {
			this.imgSelect.appendChild(E('option', { 'value': '' },
				'（没扫到本地镜像 — U 盘根目录要放 .img / .img.gz / .gz）'));
		} else {
			this.imgSelect.appendChild(E('option', { 'value': '' }, '— 选一个 —'));
			items.forEach(function(it) {
				this.imgSelect.appendChild(E('option', { 'value': it.path },
					it.path + '  (' + it.size_mb + ' MiB)'));
			}.bind(this));
		}

		// 下拉框 ↔ 地址栏 双向同步（v0.6.5）
		if (this.srcInput) {
			var cur = (this.srcInput.value || '').trim();
			if (cur) {
				for (var i = 0; i < items.length; i++) {
					if (items[i].path === cur) { this.imgSelect.value = cur; break; }
				}
			} else if (items.length === 1) {
				// 只扫到一个镜像、地址栏还空着 → 直接填上，省一次点选
				this.srcInput.value = items[0].path;
				this.imgSelect.value = items[0].path;
			}
		}

		var note = '找到 ' + items.length + ' 个';
		if (d && d.depth) note += '（深度 ' + d.depth + '）';
		if (d && d.took !== undefined && d.took !== null) note += '，耗时 ' + d.took + 's';
		if (d && d.partial) note += ' · ⚠ 扫描超时被截断，只列了已扫到的（把镜像放 U 盘根目录，或点「深扫 3 层」）';
		if (fromCache) note += ' · 上次结果';
		this.setImgNote(note);

		if (d && d.roots && !fromCache)
			this.setDiag('扫描根目录: ' + String(d.roots).replace(/\s+/g, ' ') + '  ·  找到 ' + items.length + ' 个');
	},

	// 上次扫描的缓存（/tmp/g68-images.json）：秒回，纯为让页面立刻有内容
	loadCachedImages: function() {
		var self = this;
		return execT([ 'images', '--cached' ], 6000).then(function(r) {
			var d = parseJSON(r.stdout, null);
			if (d && d.items && d.items.length) self.applyImages(d, true);
		}).catch(function() { /* 缓存拿不到不影响 */ });
	},

	scanImages: function(deep) {
		var self = this;
		if (this.imgScanning) {
			ui.addNotification(null, E('p', {}, '上一次扫描还在跑，稍等…'), 'info');
			return Promise.resolve();
		}
		this.imgScanning = true;
		this.setImgNote(deep ? '正在深扫（最多 3 层，8 秒预算）…' : '正在扫描 U 盘根目录…');
		// 后端预算 8 秒；前端最多等到 20 秒（预算 + 挂载/JSON 的余量），
		// 超时就当失败处理，绝不把页面吊死
		return execT(deep ? [ 'images', '--deep' ] : [ 'images' ], 20000).then(function(r) {
			var d = parseJSON(r.stdout, null);
			if (!d) throw new Error('g68-install images 返回的不是 JSON');
			self.applyImages(d, false);
		}).catch(function(e) {
			self.setImgNote('扫描失败/超时：' + errText(e) + ' —— 可点「重新扫描镜像」再试');
			self.setDiag('扫描失败：' + errText(e));
		}).then(function() {
			self.imgScanning = false;
		});
	},

	renderDisks: function() {
		var box = this.diskBox, self = this;
		while (box.firstChild)
			box.removeChild(box.firstChild);

		if (!this.disks.length) {
			if (this.listErr) {
				// v0.6.11：读磁盘列表失败 ≠ 没有盘。照实说，并给出下一步。
				box.appendChild(E('p', { 'style': 'background:#fdecea; border:1px solid #f5c2c0; ' +
					'padding:.5em .7em; border-radius:4px' }, [
					E('strong', {}, '⚠ 读磁盘列表失败：' + this.listErr),
					E('br'),
					'不是没有盘，是「g68-install list」没返回结果。点「重新扫描磁盘」重试；' +
						'还不行就在「系统 → 命令行」里跑 g68-install diag 看自检输出（会把内核表和磁盘表都打出来）。'
				]));
			} else {
				box.appendChild(E('p', {}, '没扫到磁盘（/sys/block 里没有 sd* / nvme*n* / mmcblk*）。' +
					'插上 U 盘或确认 NVMe 识别后再点「重新扫描磁盘」。'));
			}
			this.renderSpace();
			return;
		}

		this.disks.forEach(function(d) {
			var radio = E('input', {
				'type': 'radio', 'name': 'g68disk', 'value': d.dev,
				// v0.6.7：选中就顺手检测这块盘有没有未分配空间（只读 sysfs，< 100ms）
				'click': function() { self.sel = d.dev; self.detectSpace(d.dev); self.renderSpace(); }
			});
			var plist = (d.parts || []).map(function(p) {
				return p.name + '(' + p.size + (p.fstype ? ',' + p.fstype : '') + ')';
			}).join(' ');

			box.appendChild(E('label', { 'style': 'display:block; margin:.35em 0; cursor:pointer' }, [
				radio,
				E('code', { 'style': 'margin-left:.5em' }, '/dev/' + d.dev),
				E('span', {}, '  ' + d.size_gib + ' GiB · ' + d.model),
				E('div', { 'style': 'margin-left:1.8em; opacity:.75' },
					(d.parts && d.parts.length) ? ('分区: ' + plist) : '空盘/无分区表'),
				// v0.6.11：内核里的分区表还是旧的（dd 完整盘镜像后常见）→ 直接在卡片上点出来
				d.stale ? E('div', { 'style': 'margin-left:1.8em; color:#a15c00' },
					'⚠ 内核里的分区表还是旧的（上面列的是磁盘上真正的分区）—— 点「重新扫描磁盘」让内核重读')
					: null
			]));
		});
		this.renderSpace();
	},

	// ---------- v0.6.7：未分配空间 → 一键扩容 / 新建 Docker 分区 ----------
	// 真机场景：页面把镜像 dd 到 NVMe 之后，镜像自带的最后一个分区（rootfs_data）只有 2 GiB，
	// 盘尾还空着 235 GiB。`g68-install space <盘>` 读 sysfs（只读、< 100ms）报空余，这里自动提示，
	// 只做一件事：把最后一个分区扩到盘尾（extend）。单独划 Docker 分区让用户进系统后自己在磁盘管理里搞。
	// 写镜像成功后**自动**跑一次；也可以点按钮手动扩。
	detectSpace: function(dev, quiet) {
		var self = this;
		if (!dev) return Promise.resolve(null);
		return execT([ 'space', dev ], 8000).then(function(r) {
			var d = parseJSON(r.stdout, null);
			if (!d || d.status !== 'ok') return null;
			self.spaceMap[dev] = d;
			if (!quiet) self.renderSpace();
			return d;
		}).catch(function() { return null; });
	},

	// 页面一打开就把每块盘的空余探一遍（后端只读 sysfs，几十毫秒）
	// 这样"刷完镜像再刷新页面"也能立刻看到「还有 235 GiB 未分配」的提示，不用先去点单选框。
	detectAllSpaces: function() {
		var self = this, ps = [];
		(this.disks || []).slice(0, 6).forEach(function(d) {
			ps.push(self.detectSpace(d.dev, true));
		});
		return Promise.all(ps).then(function() { self.renderSpace(); });
	},

	renderSpace: function() {
		var box = this.spaceBox, self = this, dev = this.sel;
		if (!box) return;
		while (box.firstChild)
			box.removeChild(box.firstChild);

		if (!dev) {
			box.appendChild(E('p', { 'style': 'opacity:.85; font-size:.92em' },
				'↑ 选一块磁盘：这里会显示分区表 + 剩余未分配空间；可指定 OVN（rootfs_data）分区大小、' +
				'新建/删除分区（新建默认格式化 ext4，Docker 推荐 -I 4096）。'));
			Object.keys(this.spaceMap).forEach(function(k) {
				var sd = self.spaceMap[k];
				if (sd && sd.status === 'ok' && sd.free_mb >= 1024) {
					box.appendChild(E('p', { 'style': 'font-size:.92em' }, [
						E('strong', {}, '⚠ /dev/' + k + ' 盘尾还有 ' + (sd.free_mb / 1024).toFixed(1) + ' GiB 未分配'),
						' —— 选上它就能调整 OVN 大小，或新建/删除分区'
					]));
				}
			});
			return;
		}
		var d = this.spaceMap[dev];
		if (!d) {
			box.appendChild(E('p', { 'style': 'opacity:.85' }, '正在检测 /dev/' + dev + ' 的分区表与未分配空间…'));
			return;
		}
		var freeGiB = (d.free_mb / 1024).toFixed(1);
		// v0.6.16（B1）：MBR 主分区槽位（后端 space 从分区表算出来的；GPT 无此限制 → slotsLeft<0）
		var isDos = (d.table === 'dos');
		var slotsLeft = (typeof d.mbr_slots_left === 'number') ? d.mbr_slots_left : -1;
		var mbrFull = isDos && !!d.mbr_full;

		box.appendChild(E('p', {}, [
			E('strong', {}, '/dev/' + dev + '（' + d.table + '）'),
			' 总 ' + d.total_mb + ' MiB；剩余未分配 ', E('strong', {}, freeGiB + ' GiB'),
			'（' + d.free_mb + ' MiB）',
			(isDos && slotsLeft >= 0 ? '；MBR 主分区槽位已用 ' + (4 - slotsLeft) + '/4' : '')
		]));

		// v0.6.10：内核里的分区表还是旧的（dd 完整盘镜像后内核没重读）→ 明确提示，且不给动表。
		// 真机现场：fdisk 看到 p1 16M / p2 1000M / p3 2G，页面显示 p1 511M / p2 2999M、p3 消失。
		if (d.stale) {
			box.appendChild(E('p', {
				'style': 'background:#fff3cd; border:1px solid #f0c36d; padding:.5em .7em; border-radius:4px'
			}, [
				E('strong', {}, '⚠ 内核里的分区表还是旧的（下面列的是磁盘上真正的分区）'),
				E('br'),
				'dd 只改了磁盘，内核没重读分区表（/dev 里连 p3 都还没有）—— 这时去改分区会改到旧表上。' +
					'点「重新扫描磁盘」（会先让内核重读分区表）；不行就重启一次再看。'
			]));
		}

		// ---- v0.6.16（B1）：MBR 主分区槽位提示（动态判断，全从后端读出来的分区表算，不写死盘名/分区号/容量） ----
		//   ① 已用满 4 个主分区 + 盘尾还有空间 → 黄条写明「建不了新分区」+ 一键把最后分区扩到最大（grow + resize2fs，数据保留）
		//   ② 还剩 1 个槽位（第 4 个分区）→ 提前警告：建完这个就不能再新建分区了
		if (mbrFull) {
			var mbrWhy = '';
			var canGrowMax = (!d.stale && d.growable && d.last_max_mb && d.last_max_mb > d.last_size_mb);
			if (!canGrowMax) {
				mbrWhy = d.stale ? '内核分区表还是旧的 —— 先点「重新扫描磁盘」重读分区表，再扩。'
					: (d.last_in_use ? '最后分区 /dev/' + d.last_part + ' 正在使用（' + d.last_in_use + '）—— 先 unmount 再扩。'
						: '（最后分区不是 ext2/3/4，或者盘尾已经没有可扩的空间）');
			}
			var mbrNode = E('div', { 'class': 'alert-message warning', 'style': 'font-size:.93em; margin:.5em 0' }, [
				E('strong', {}, '⚠ MBR 分区表 4 个主分区已满，剩下 ' + freeGiB + ' GiB 建不了新分区'),
				E('br'), 'MBR（dos）每块盘最多 4 个主分区（这个盘现在已用 ' + (4 - (slotsLeft < 0 ? 0 : slotsLeft)) +
					'/4 个）—— 盘尾这 ' + freeGiB + ' GiB 只能用「并进最后分区」的方式用起来（数据保留）：',
				E('br'), 'sfdisk -N ' + d.last_num + ' 改表 → e2fsck -f -p → resize2fs 扩文件系统（几秒~几分钟，过程中别断电、别重启）',
				(mbrWhy ? E('div', { 'style': 'margin-top:.3em' }, mbrWhy) : '')
			]);
			box.appendChild(mbrNode);
			if (canGrowMax) {
				box.appendChild(E('p', { 'style': 'margin:.2em 0' }, [
					E('button', {
						'class': 'cbi-button cbi-button-action important',
						'click': ui.createHandlerFn(this, function() { return self.handleGrowMax(); })
					}, '把最后分区 /dev/' + d.last_part + ' 扩到 ' + d.last_max_mb + ' MiB（' + d.last_size_mb + ' → ' + d.last_max_mb + ' MiB，数据保留）')
				]));
			}
		} else if (isDos && slotsLeft === 1) {
			box.appendChild(E('div', { 'class': 'alert-message warning', 'style': 'font-size:.93em; margin:.5em 0' }, [
				E('strong', {}, '⚠ MBR 还剩 1 个主分区槽位（第 4 个，也是最后一个）'),
				E('br'), '再新建一个主分区之后，MBR 就再也不能新建分区了 —— 盘尾剩下的空间只能靠「把最后分区扩到最大」用起来。' +
					'所以这一个槽位要么一次建到最大，要么留着别用（以后扩最后分区）。GPT 盘没有这个限制。'
			]));
		}

		// ---- 分区列表 + 删除（在用 / 挂载的分区不给删） ----
		var parts = d.parts || [];
		if (parts.length) {
			parts.forEach(function(p) {
				var row = [
					E('code', {}, '/dev/' + p.part), ' ' + p.size_mb + ' MiB  ' + (p.fs || '未知')
				];
				// v0.6.15：每个分区的文件系统实际大小都算出来了 —— 比分区小就在这一行标出来
				if (p.fs_short) {
					row.push(E('span', { 'style': 'color:#c00' },
						'  ⚠ 文件系统只有 ' + p.fs_mb + ' MiB（分区 ' + p.size_mb + ' MiB）'));
				}
				if (p.in_use) {
					row.push(E('span', { 'style': 'opacity:.85' }, '  （在用：' + p.in_use + '，不能删）'));
				} else if (d.stale) {
					row.push(E('span', { 'style': 'opacity:.85' }, '  （内核表还是旧的，重读分区表后才能删）'));
				} else {
					row.push(' ');
					row.push(E('button', {
						'class': 'cbi-button cbi-button-negative',
						'click': ui.createHandlerFn(self, function() { return self.handlePartDel(dev, p.num, p.part); })
					}, '删除'));
				}
				// 非最后分区的 fs_short → 按钮就在它自己这一行（最后分区的按钮在下面黄条处）
				if (p.fs_short && p.num !== d.last_num && !d.stale) {
					if (p.in_use) {
						row.push(E('span', { 'style': 'opacity:.85' }, '  （在用：先 unmount 才能扩文件系统）'));
					} else {
						row.push(' ');
						row.push(E('button', {
							'class': 'cbi-button cbi-button-action important',
							'click': ui.createHandlerFn(self, function() {
								return self.handleResizeFs(p.num, p.part, p.fs_mb, p.size_mb);
							})
						}, '扩到分区大小（' + p.fs_mb + ' → ' + p.size_mb + ' MiB）'));
					}
				}
				box.appendChild(E('p', { 'style': 'margin:.15em 0' }, row));
			});
		} else {
			box.appendChild(E('p', { 'style': 'opacity:.85' }, '（没有分区 / 没有分区表）'));
		}

		// v0.6.10：内核表还是旧的 → 上面只列分区，不给调整/新建入口（先在旧表上动会改错）
		if (d.stale) return;

		// ---- OVN（最后分区）指定大小扩容（只扩不缩；不再自动扩到最大） ----
		box.appendChild(E('p', { 'style': 'margin:.6em 0 .1em 0' }, [
			E('strong', {}, 'OVN / 最后分区 '),
			E('code', {}, '/dev/' + d.last_part),
			'：' + d.last_size_mb + ' MiB（' + (d.last_fs || '未知') + '）' +
			(d.last_max_mb ? '，最大可到 ' + d.last_max_mb + ' MiB' : '')
		]));
		if (!d.growable) {
			var why = d.last_in_use ? ('目标分区正在使用：' + d.last_in_use + ' —— 先 unmount 再调整')
				: '（最后分区不是 ext2/3/4，或没有空余空间 —— 调整只支持 ext2/3/4 且有未分配空间）';
			box.appendChild(E('p', { 'style': 'opacity:.85' }, why));
		} else {
			var ovnIn = E('input', {
				'type': 'number', 'class': 'cbi-input-text', 'style': 'width:8em',
				'min': d.last_size_mb + 1, 'max': d.last_max_mb || 0,
				'placeholder': String(d.last_max_mb || ''),
				'value': (this.ovnVal != null ? String(this.ovnVal) : ''),
				'input': function(ev) { self.ovnVal = ev && ev.target ? ev.target.value : self.ovnVal; }
			});
			box.appendChild(E('p', {}, [
				'指定新大小（MiB）：', ovnIn, ' ',
				E('button', {
					'class': 'cbi-button cbi-button-action',
					'click': ui.createHandlerFn(this, function() { return self.handleGrow(); })
				}, '调整 /dev/' + d.last_part + ' 大小')
			]));
			box.appendChild(E('div', { 'style': 'opacity:.8; font-size:.9em' },
				'只能扩不能缩（当前 ' + d.last_size_mb + ' MiB，最大 ' + (d.last_max_mb || d.last_size_mb) + ' MiB）；' +
				'sfdisk -N → e2fsck -f -p → resize2fs，数据保留，别断电；扩容期间不要重启。'));
		}

		// ---- v0.6.15：**扫描每个分区**（不只最后分区），文件系统比分区小 → 黄条 + 一键扩文件系统 ----
		//   真机：写完 immortalwrt 镜像，分区 2 GiB，但里面那个 ext4 只有几 MB
		//   → 进正式系统后 df /overlay 只有几 MB，得自己格式化一次才好。
		//   后端 `space` 现在对**每个** ext 分区读超级块算 fs_mb / fs_short（原来只看最后一个分区，
		//   如果短的是 p1 或 p2 就完全看不到）。这里：顶部汇总一条黄条，非最后分区的按钮在分区列表自己那行。
		var shortParts = (d.parts || []).filter(function(p) { return p.fs_short; });
		if (!shortParts.length && d.fs_short) {
			shortParts = [ { num: d.last_num, part: d.last_part, fs_mb: d.last_fs_mb, size_mb: d.last_size_mb } ];
		}
		if (shortParts.length) {
			var shortLines = shortParts.map(function(p) {
				return '⚠ /dev/' + p.part + ' 的文件系统只有 ' + p.fs_mb + ' MiB，但分区有 ' + p.size_mb + ' MiB。';
			});
			box.appendChild(E('div', { 'class': 'alert-message warning', 'style': 'font-size:.93em; margin:.5em 0' }, [
				E('strong', {}, shortLines.join(' ')),
				E('br'), '如果这是 OpenWrt / immortalwrt 的 rootfs_data（overlay），进正式系统后 ' +
					'df /overlay 就只会有几 MB —— 镜像里那个 ext4 本来就是按几 MB 建的。',
				E('br'), '点下面的按钮把文件系统扩到整个分区（e2fsck -f -p → resize2fs，**不动分区表、数据保留**，几秒就到），' +
					'然后重启进正式系统即可。',
				(shortParts.some(function(p) { return p.num !== d.last_num; })
					? E('div', { 'style': 'margin-top:.3em' },
						'非最后分区的按钮在上面的分区列表里、它自己那一行（「扩到分区大小…」）。')
					: '')
			]));
			if (d.fs_short) {
				box.appendChild(E('p', {}, [
					E('button', {
						'class': 'cbi-button cbi-button-action important',
						'click': ui.createHandlerFn(this, function() { return self.handleResizeFs(); })
					}, '把 ext4 扩到分区大小（' + d.last_fs_mb + ' → ' + d.last_size_mb + ' MiB）')
				]));
			}
		}

		// ---- 在剩余空间新建分区 + 默认格式化 ext4（-I inode_size，Docker 推荐 4096） ----
		box.appendChild(E('div', { 'style': 'margin-top:.8em; padding-top:.4em; border-top:1px solid #ddd' }, [
			E('p', { 'style': 'margin:.2em 0' }, [
				E('strong', {}, '剩余空间新建分区'),
				'（默认立即格式化为 ext4；新建前不会动已有分区）',
				(isDos && slotsLeft > 0 ? '　MBR 还剩 ' + slotsLeft + ' 个主分区槽位' : '')
			])
		]));
		if (mbrFull) {
			// v0.6.16（B1）：MBR 4 个主分区已满 → 新建必然失败（后端会拦），这里不再给按钮
			box.appendChild(E('p', { 'style': 'opacity:.85' }, 'MBR 的 4 个主分区槽位已经用满，不能再新建分区 —— 盘尾未分配空间请用上面的「把最后分区扩到最大」用起来（数据保留）。GPT 盘没有这个限制。'));
		} else if (d.free_mb >= 8) {
			// v0.6.12：把「最大可建多少」写清楚，并且**默认就填最大值**（真机反馈：填多少合适没概念）
			var defSz = (this.partVal != null && this.partVal !== '') ? String(this.partVal) : String(d.free_mb);
			var szIn = E('input', {
				'type': 'number', 'class': 'cbi-input-text', 'style': 'width:7em',
				'min': 8, 'max': d.free_mb, 'placeholder': '最大 ' + d.free_mb + ' MiB',
				'value': defSz,
				'input': function(ev) {
					self.partVal = ev && ev.target ? ev.target.value : self.partVal;
					// 大小改了 → inode 数估算跟着变（inodeHint 在这之后才定义，事件触发时已存在）
					if (inodeHint) inodeHint.textContent = inodeNote(self.partVal || d.free_mb, self.inodeVal);
				}
			});
			// v0.6.13：inode_size（-I）= 下拉预设 + 右边数字可改，选了就出说明（含 inode 数估算）
			var inodeHint = E('div', {
				'style': 'font-size:.92em; opacity:.9; margin:.1em 0 .4em 0; line-height:1.45'
			}, '');
			var curInode = String(this.inodeVal || '4096');
			var inodeIn = E('input', {
				'type': 'number', 'class': 'cbi-input-text', 'style': 'width:5em',
				'min': 128, 'max': 4096, 'step': 1, 'value': curInode,
				'input': function(ev) {
					self.inodeVal = ev && ev.target ? ev.target.value : self.inodeVal;
					// 手改数字 → 下拉框跟着跳到对应预设（不在预设里就选「自定义」）
					inodeSel.value = INODE_HINT[parseInt(self.inodeVal, 10)] ? String(parseInt(self.inodeVal, 10)) : '';
					inodeHint.textContent = inodeNote(self.partVal || d.free_mb, self.inodeVal);
				}
			});
			var inodeSel = E('select', {
				'class': 'cbi-input-select',
				'change': function(ev) {
					var v = (ev && ev.target ? ev.target.value : inodeSel.value) || '';
					if (v) {                       // 选了预设 → 直接写进右边那个数字框
						self.inodeVal = String(v);
						inodeIn.value = String(v);
					}
					inodeHint.textContent = inodeNote(self.partVal || d.free_mb, self.inodeVal);
				}
			});
			INODE_PRESETS.forEach(function(p) {
				inodeSel.appendChild(E('option', { 'value': String(p.v) }, p.t));
			});
			inodeSel.appendChild(E('option', { 'value': '' }, '自定义…（右边填 128~4096）'));
			inodeSel.value = (curInode === '128' || curInode === '256' || curInode === '512' ||
				curInode === '1024' || curInode === '2048' || curInode === '4096') ? curInode : '';
			inodeHint.textContent = inodeNote(defSz, curInode);
			var labelIn = E('input', {
				'type': 'text', 'class': 'cbi-input-text', 'style': 'width:8em',
				'value': String(this.labelVal || 'g68data'),
				'input': function(ev) { self.labelVal = ev && ev.target ? ev.target.value : self.labelVal; }
			});
			box.appendChild(E('p', { 'style': 'margin:.2em 0' }, [
				E('strong', {}, '最大可建 ' + d.free_mb + ' MiB（' + (d.free_mb / 1024).toFixed(1) +
					' GiB）'), ' —— 默认已填上这个最大值，可以改小'
			]));
			box.appendChild(E('p', {}, [
				'大小（MiB）：', szIn,
				'  inode_size（-I）：', inodeSel, ' ', inodeIn,
				'  卷标：', labelIn, ' ',
				E('button', {
					'class': 'cbi-button cbi-button-action important',
					'click': ui.createHandlerFn(this, function() { return self.handlePartAdd(); })
				}, '新建分区并格式化 ext4')
			]));
			box.appendChild(inodeHint);
			// v0.6.13：这一栏要醒目（真机反馈：灰字说明看不清，点完不知道在干什么）——
			//   直接用 LuCI 的黄色 alert 样式，把流程/默认值/风险写全。
			box.appendChild(E('div', { 'class': 'alert-message warning', 'style': 'font-size:.93em' }, [
				E('strong', {}, '新建 → sfdisk --append（1 MiB 对齐）→ 回读校验 → mke2fs -t ext4 -I -L -F（立即格式化，新分区数据不可恢复）。'),
				E('br'), 'Docker/overlay 推荐 -I 4096（默认 4096）；普通数据盘用 256（mke2fs 默认，inode 最多）；' +
					'MBR 分区表最多 4 个主分区，GPT 无此限制。',
				E('br'), '格式化时 mke2fs 带 -E lazy_itable_init=1（只写元数据 + journal，几秒~几十秒），' +
					'页面每 3 秒刷新日志（会看到「⏳ mke2fs：已跑 N 秒」心跳）+ 进度条斜纹在动 —— 那就说明后台还活着，别断电。'
			]));
		} else {
			box.appendChild(E('p', { 'style': 'opacity:.85' }, '没有足够的未分配空间（< 8 MiB），无法新建分区。'));
		}
	},

	// v0.6.15：把指定分区的 ext4 文件系统扩到整个分区（e2fsck + resize2fs，不动分区表）
	//   参数都可省：省了就是最后分区（老用法 / 顶部黄条那个大按钮）
	handleResizeFs: function(pnum, pbn, fsMb, partMb) {
		var self = this, dev = this.sel;
		if (!dev) return Promise.resolve();
		var d = this.spaceMap[dev] || {};
		pnum = pnum || d.last_num;
		pbn = pbn || d.last_part;
		fsMb = fsMb || d.last_fs_mb || 0;
		partMb = partMb || d.last_size_mb || 0;
		if (!pbn) return Promise.resolve();
		return ui.showModal('把 /dev/' + pbn + ' 的 ext4 扩到分区大小', [
			E('p', {}, '/dev/' + pbn + '：文件系统现在 ' + fsMb +
				' MiB，分区 ' + partMb + ' MiB。'),
			E('ul', {}, [
				E('li', {}, 'e2fsck -f -p /dev/' + pbn + ' → resize2fs /dev/' + pbn),
				E('li', {}, ['只动文件系统，', E('strong', {}, '不动分区表'), '；数据保留（这不是重新格式化）']),
				E('li', {}, '分区正在挂载/使用时会被拒绝（脚本不会去卸载别人的分区）')
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, '返回（不做任何改动）'),
				' ',
				E('button', { 'class': 'btn cbi-button-negative', 'click': ui.createHandlerFn(self, function() {
					ui.hideModal();
					return self.startResizeFs(dev, pnum, pbn);
				}) }, '确认扩容文件系统')
			])
		]);
	},

	startResizeFs: function(dev, pnum, pbn) {
		var self = this;
		this.lastOp = 'resizefs';
		this.lastResizeNum = pnum || null;
		this.growPending = true;      // 复用扩容的「进行中」横幅 + 禁止重启
		ui.addNotification(null, E('p', {},
			'已开始把 /dev/' + (pbn || dev) + ' 的 ext4 扩到分区大小（e2fsck + resize2fs）—— 请勿重启、不要断电'), 'info');
		this.renderStatus();
		var args = [ 'resizefs', dev ];
		if (pnum) args.push(String(pnum));
		args.push('--bg');
		return execT(args, 15000).then(function() {
			return self.pollStatus();
		}).catch(function(e) {
			ui.addNotification(null, E('p', {}, '启动扩容文件系统失败: ' + errText(e)), 'error');
			self.setDiag('启动扩容文件系统失败：' + errText(e));
		});
	},

	// v0.6.16（B1）：MBR 4 个主分区已满时的一键「把最后分区扩到最大」—— 复用现成的 grow（sfdisk -N + e2fsck + resize2fs），
	//   最大值 = 后端按分区表算出来的 last_max_mb（不写死任何容量）
	handleGrowMax: function() {
		var dev = this.sel;
		if (!dev) return Promise.resolve();
		var d = this.spaceMap[dev] || {};
		if (!d.growable || !d.last_max_mb || d.last_max_mb <= d.last_size_mb) {
			ui.addNotification(null, E('p', {}, '这块盘现在不能扩到最大（最后分区不是 ext2/3/4 / 分区在用 / 盘尾没空间）'), 'warning');
			return Promise.resolve();
		}
		this.ovnVal = String(d.last_max_mb);
		return this.handleGrow(d.last_max_mb);
	},

	handleGrow: function(mbOverride) {
		var self = this, dev = this.sel;
		if (!dev) return Promise.resolve();
		var d = this.spaceMap[dev] || {};
		if (!d.growable) {
			ui.addNotification(null, E('p', {}, '这块盘现在不能调整大小（最后分区不是 ext2/3/4 / 没有空余 / 分区在用）'), 'warning');
			return Promise.resolve();
		}
		var mb = parseInt(mbOverride != null ? mbOverride : (this.ovnVal != null ? this.ovnVal : ''), 10);
		if (!mb || mb <= d.last_size_mb) {
			ui.addNotification(null, E('p', {}, '请填一个大于当前 ' + d.last_size_mb + ' MiB 的新大小'), 'warning');
			return Promise.resolve();
		}
		if (d.last_max_mb && mb > d.last_max_mb) {
			ui.addNotification(null, E('p', {}, '超过最大可扩 ' + d.last_max_mb + ' MiB（盘尾空间不够）'), 'warning');
			return Promise.resolve();
		}
		var restGiB = (d.free_mb / 1024 - (mb - d.last_size_mb) / 1024);
		var restTxt = restGiB > 0.05
			? '（剩下约 ' + restGiB.toFixed(1) + ' GiB 继续保留为未分配空间）'
			: '（盘尾未分配空间会全部用掉）';
		return ui.showModal('调整 OVN 分区 /dev/' + d.last_part, [
			E('p', {}, '把 /dev/' + d.last_part + ' 从 ' + d.last_size_mb + ' MiB 扩到 ' + mb + ' MiB' + restTxt),
			E('ul', {}, [
				E('li', {}, '改分区表（sfdisk -N ' + d.last_num + '）→ e2fsck -f -p → resize2fs'),
				E('li', {}, 'ext4 扩容就地做、数据保留；只能扩不能缩；', E('strong', {}, '过程中不要断电、不要重启')),
				E('li', {}, '分区在用会被拒绝（脚本不会去卸载别人的分区）')
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, '返回（不做任何改动）'),
				' ',
				E('button', { 'class': 'btn cbi-button-negative', 'click': ui.createHandlerFn(self, function() {
					ui.hideModal();
					return self.startGrow(dev, mb);
				}) }, '确认调整大小')
			])
		]);
	},

	startGrow: function(dev, mb) {
		var self = this;
		this.lastOp = 'grow';
		this.growPending = true;
		this.growDone = false;
		ui.addNotification(null, E('p', {}, '已开始把 /dev/' + dev + ' 扩到 ' + mb + ' MiB —— 请勿重启、不要断电（e2fsck + resize2fs 需要时间），进度看下面'), 'info');
		this.renderStatus();
		return execT([ 'grow', dev, String(mb), '--bg' ], 15000).then(function() {
			return self.pollStatus();
		}).catch(function(e) {
			ui.addNotification(null, E('p', {}, '启动扩容失败: ' + errText(e)), 'error');
			self.setDiag('启动扩容失败：' + errText(e));
		});
	},

	handlePartAdd: function() {
		var self = this, dev = this.sel;
		if (!dev) return Promise.resolve();
		var d = this.spaceMap[dev] || {};
		var size = parseInt(this.partVal, 10);
		if (!size) size = parseInt(d.free_mb, 10);      // 没填 → 按最大值（和输入框默认一致）
		var inode = parseInt(this.inodeVal || '4096', 10);
		var label = String(this.labelVal || 'g68data').replace(/[^A-Za-z0-9_.-]/g, '');
		if (!size || size < 8) {
			ui.addNotification(null, E('p', {}, '请填写新分区大小（MiB，至少 8）'), 'warning');
			return Promise.resolve();
		}
		if (size > d.free_mb) {
			ui.addNotification(null, E('p', {}, '空间不足：要 ' + size + ' MiB，剩余只有 ' + d.free_mb + ' MiB'), 'warning');
			return Promise.resolve();
		}
		if (!inode || inode < 128 || inode > 4096) {
			ui.addNotification(null, E('p', {}, 'inode_size（-I）填 128~4096；Docker 推荐 4096'), 'warning');
			return Promise.resolve();
		}
		if (!label) label = 'g68data';
		return ui.showModal('新建分区并格式化 ext4', [
			E('p', {}, '在 /dev/' + dev + ' 盘尾未分配空间新建 ' + size + ' MiB 分区，并立即用 mke2fs 格式化为 ext4' +
				'（卷标 ' + label + '，inode_size -I ' + inode + '）。'),
			E('ul', {}, [
				E('li', {}, 'sfdisk --append（1 MiB 对齐）→ 回读 sysfs 校验 → mke2fs -t ext4 -I ' + inode + ' -L ' + label + ' -F'),
				E('li', {}, E('strong', {}, '新分区会被立即格式化，里面的数据不可恢复')),
				E('li', {}, 'Docker/overlay 推荐 -I 4096（默认就是 4096）'),
				E('li', {}, '只动剩余未分配空间，不影响已有分区；MBR 最多 4 个主分区')
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, '返回（不做任何改动）'),
				' ',
				E('button', { 'class': 'btn cbi-button-negative', 'click': ui.createHandlerFn(self, function() {
					ui.hideModal();
					return self.startPartAdd(dev, size, inode, label);
				}) }, '确认新建并格式化')
			])
		]);
	},

	startPartAdd: function(dev, size, inode, label) {
		var self = this;
		this.lastOp = 'partadd';
		this.partPending = true;
		ui.addNotification(null, E('p', {}, '已开始新建分区：' + size + ' MiB ext4（-I ' + inode + '，卷标 ' + label + '）'), 'info');
		return execT([ 'partadd', dev, String(size), '--inode', String(inode), '--label', String(label), '--bg' ], 15000).then(function() {
			return self.pollStatus();
		}).catch(function(e) {
			ui.addNotification(null, E('p', {}, '启动新建分区失败: ' + errText(e)), 'error');
			self.setDiag('启动新建分区失败：' + errText(e));
		});
	},

	handlePartDel: function(dev, num, part) {
		var self = this;
		return ui.showModal('删除分区 /dev/' + part, [
			E('p', {}, '确认删除 /dev/' + part + '？该分区上的数据会丢失，空间回收为未分配。'),
			E('ul', {}, [
				E('li', {}, 'sfdisk --force --delete ' + dev + ' ' + num),
				E('li', {}, '分区在用（挂载/swap）会被拒绝，脚本不会去卸载'),
				E('li', {}, E('strong', {}, '删除不可恢复（除非重新新建）'))
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, '返回（不做任何改动）'),
				' ',
				E('button', { 'class': 'btn cbi-button-negative', 'click': ui.createHandlerFn(self, function() {
					ui.hideModal();
					return self.startPartDel(dev, num);
				}) }, '确认删除分区')
			])
		]);
	},

	startPartDel: function(dev, num) {
		var self = this;
		this.lastOp = 'partdel';
		this.partPending = true;
		ui.addNotification(null, E('p', {}, '已开始删除分区 /dev/' + dev + ' 的第 ' + num + ' 个分区'), 'info');
		return execT([ 'partdel', dev, String(num), '--bg' ], 15000).then(function() {
			return self.pollStatus();
		}).catch(function(e) {
			ui.addNotification(null, E('p', {}, '启动删除分区失败: ' + errText(e)), 'error');
			self.setDiag('启动删除分区失败：' + errText(e));
		});
	},

	renderStatus: function() {
		var box = this.statusBox, st = this.status || {};
		while (box.firstChild)
			box.removeChild(box.firstChild);

		// 正在扩容（自动扩容刚排上队也算）：st.op 由后端写（/tmp/g68-install.op），
		// 页面刷新后不知道 lastOp 也能认出来。
		var op = st.op || this.lastOp || '';
		// v0.6.14：resizefs（只扩文件系统）也走同一套「扩容进行中」横幅/禁止重启
		var growBusy = this.growPending || (st.running && (op === 'grow' || op === 'resizefs'));
		// v0.6.12：新建/删除分区（mke2fs 格式化大分区要几十秒~几分钟）同样要挂「进行中，请勿断电」的横幅
		var partBusy = this.partPending || (st.running && (op === 'partadd' || op === 'partdel'));
		var pct = Math.max(0, Math.min(100, parseInt(st.percent || '0', 10) || 0));
		// v0.6.13：心跳行 → 「已跑 N 秒 / 已写 M MiB」（后台还活着的最直接证据）
		var beat = beatInfo(st.log_tail);
		var line = st.running ? ('正在执行: ' + (st.progress || '…') + '（' + pct + '%）')
			: (st.exit && st.exit !== '0' && st.exit !== '-' ? ('上次失败，退出码 ' + st.exit)
				: (st.exit === '0' ? '上次执行：完成' : '空闲'));
		if (st.running && beat)
			line += ' —— ⏳ 已跑 ' + beat.sec + ' 秒（该盘已写 ' + fmtNum(beat.mib) + ' MiB ≈ ' +
				(beat.mib / 1024).toFixed(1) + ' GiB），还在跑，别断电';
		if (growBusy)
			line += ' —— 正在扩容，请勿重启、不要断电（盘越大越久，可能几分钟）';
		else if (partBusy)
			line += ' —— 正在' + (op === 'partdel' ? '删除分区' : '新建分区并格式化') + '，请不要断电（格式化大分区要几十秒~几分钟）';

		box.appendChild(E('p', {}, line));
		box.appendChild(E('div', {
			'style': 'height:14px; background:#ddd; border-radius:7px; overflow:hidden; margin:.4em 0'
		}, [
			E('div', {
				// v0.6.13：跑着的时候给填充条加斜纹动画 —— 一步一步走完之前，条子也在动，
				//   一眼就看出「还在干活」而不是死机（真机反馈：卡在 66% 一动不动）。
				'class': st.running ? 'g68fill' : '',
				'style': 'height:100%; width:' + pct + '%; background:' +
					(st.running ? '#2f7ed8' : (st.exit === '0' ? '#3fa34d' : (st.exit && st.exit !== '-' ? '#c0392b' : '#999'))) +
					'; transition:width .3s'
			})
		]));
		// 步骤进度（1/3 → 2/3 → 3/3）：直接把「现在在第几步」摊开写
		if (st.running) {
			box.appendChild(E('div', { 'style': 'font-size:.92em; opacity:.9; margin:-.2em 0 .4em 0' },
				(beat ? '进度条斜纹在动 = 后台还活着；' : '') +
				'心跳行每 2 秒写一条到下面日志，页面每 3 秒取一次：' +
				(op === 'partadd' ? ' 1/3 sfdisk 建分区 → 2/3 mke2fs 格式化 → 3/3 收尾'
					: (op === 'resizefs' ? ' 1/2 e2fsck 检查文件系统 → 2/2 resize2fs 扩到整个分区'
					: (op === 'grow' ? ' 1/3 sfdisk 改表 → 2/3 e2fsck 检查 → 3/3 resize2fs 扩容'
						: (op === 'partdel' ? ' 1/2 sfdisk 删分区 → 2/2 收尾' : ' 写入 → 校验 → 收尾'))))));
		}

		// v0.6.8：扩容进行中的大号提示（别再让人以为卡住去点重启）
		if (growBusy) {
			box.appendChild(E('p', {
				'style': 'background:#fff3cd; border:1px solid #f0c36d; padding:.6em .8em; ' +
					'border-radius:4px; margin:.4em 0; font-size:1.02em'
			}, [
				E('strong', {}, '⏳ 正在扩容文件系统（e2fsck + resize2fs）——请勿重启、不要断电。'),
				E('br'), '大分区（几百 GiB）这一步要做几分钟，页面每 3 秒自动刷新；' +
					'完成后这里会出现「重启进入新系统（扩容已完成）」按钮，届时再重启。'
			]));
		}

		// v0.6.12：新建/删除分区期间也给大字横幅 + 实时日志说明（真机反馈：点完就愣住，
		// 不知道是死机还是跑完了 —— 所以把「还要多久 / 日志会自己刷新」直接写在页面上）
		if (partBusy) {
			box.appendChild(E('p', {
				'style': 'background:#e8f1fb; border:1px solid #a9c8ea; padding:.6em .8em; ' +
					'border-radius:4px; margin:.4em 0'
			}, [
				E('strong', {}, op === 'partdel' ? '⏳ 正在删除分区 —— 请不要断电。'
					: '⏳ 正在新建分区并格式化（sfdisk --append → mke2fs ext4）——请不要断电。'),
				E('br'), '大分区（几十 GiB）格式化要几十秒~几分钟；上面的进度条斜纹在动、下面的日志**每 3 秒自动刷新**，' +
					'会看到「⏳ mke2fs：已跑 N 秒」这样的心跳行。跑完这里会变成「上次执行：完成」并弹出一条提示，' +
					'不需要你刷新页面。'
			]));
		}

		box.appendChild(E('pre', {
			'style': 'max-height:22em; overflow:auto; padding:.6em; background:#111; color:#ddd; font-size:12px'
		}, st.log_tail || '(暂无日志)'));

		// v0.6.13：状态框里**不再**放重启按钮 —— 统一挪到页面最底部的「第 3 步 · 收尾」，
		//   一直在、位置固定；这里只同步它的可点状态（忙→灰掉 + 写明原因）。
		this.syncRebootUi(st);
	},

	// 页面底部那个「重启进入新系统」按钮的状态（v0.6.13）。
	//   忙（后台在跑 / 扩容、新建分区排队）→ 灰掉、写原因；空闲 → 可点。
	//   不再要求「上次 exit=0」才出现（真机反馈：上次没成功过按钮就永远不见了）。
	syncRebootUi: function(st) {
		if (!this.rebootBtn) return;
		st = st || this.status || {};
		var op = st.op || this.lastOp || '';
		var busy = !!st.running || this.growPending || this.partPending;
		var growOk = this.growDone || (op === 'grow' && !st.running && st.exit === '0');
		if (busy) {
			this.rebootBtn.textContent = '重启进入新系统（暂时不可用：后台任务还在跑）';
			this.rebootBtn.disabled = true;
			this.rebootBtn.setAttribute && this.rebootBtn.setAttribute('disabled', 'disabled');
			if (this.rebootBtn.attrs) this.rebootBtn.attrs.disabled = true;
			if (this.rebootNote)
				this.rebootNote.textContent = '⏳ 后台任务还在跑 —— 跑完会自动变回可点（现在即使点也会被拒绝，脚本不会强行重启）。';
		} else {
			this.rebootBtn.textContent = growOk ? '重启进入新系统（扩容已完成）' : '重启进入新系统';
			this.rebootBtn.disabled = false;
			this.rebootBtn.removeAttribute && this.rebootBtn.removeAttribute('disabled');
			if (this.rebootBtn.attrs) delete this.rebootBtn.attrs.disabled;
			if (this.rebootNote)
				this.rebootNote.textContent = (st.exit === '0' ? '上次执行：完成 —— 可以重启了。'
					: (st.exit && st.exit !== '-' ? '上次执行失败（退出码 ' + st.exit + '）—— 也可以重启再看一眼分区表。'
						: '空闲 —— 随时可以重启（重启后 SPI 里的应急系统仍在）。'));
		}
	},

	// 每 3 秒查一次进度。**上一次没回来就跳过这一拍**：
	// 否则 rpcd 一卡，挂住的请求会越攒越多，把浏览器每主机的 6 条连接占满。
	pollStatus: function() {
		var self = this;
		if (this.pollBusy) return Promise.resolve();
		this.pollBusy = true;
		// v0.6.10：写大盘 / gzip 解压时板子 CPU 和 IO 都满，status 偶尔会超过 8 秒才回来
		// （真机现场写盘末尾弹了「进度查询失败」）。这里放宽到 15 秒，而且**查询成功就自动清掉**
		// 那条提示 —— 一次抖动不该让页面永远挂着一句报错，看起来像坏了。
		return execT([ 'status' ], 15000).then(function(r) {
			var st = parseJSON(r.stdout, {});
			if (self.diagMsg && self.diagMsg.indexOf('进度查询失败') === 0)
				self.setDiag('');
			var wasRunning = self.lastRunning;
			self.status = st;
			self.lastRunning = !!st.running;
			self.renderStatus();
			// v0.6.7：后台任务跑完 → 重新看一眼空余空间
			//   写镜像成功 → **自动**把最后一个分区扩到最大（用户要求：默认就扩开）
			//   扩容成功/失败 / 其它失败 → 给明确提示
			if (wasRunning && !st.running) {
				var op = st.op || self.lastOp;
				self.partPending = false;      // v0.6.12：新建/删除分区的「进行中」横幅撤掉
				if (st.exit === '0' && self.sel) {
					// v0.6.9：不再自动把最后分区扩到最大！只刷新空间/分区表并提示用户自己指定大小或新建分区。
					self.growPending = false;
					self.detectSpace(self.sel).then(function(d) {
						if (op === 'image' && d) {
							ui.addNotification(null, E('p', {},
								'镜像写完：/dev/' + self.sel + ' 还剩 ' + (d.free_mb / 1024).toFixed(1) +
								' GiB 未分配 —— 可在下面指定 OVN 分区大小，或在剩余空间新建/删除分区' +
								'（新建默认格式化 ext4，Docker 推荐 -I 4096）；系统不会自动扩容/重启。'), 'info');
						} else if (op === 'resizefs' && d) {
							self.growDone = false;
							// v0.6.15：现在能扩任意分区 —— 按 lastOpArg 里记的分区号报，报不到就退回最后分区
							var rp = null, rnum = self.lastResizeNum;
							(d.parts || []).forEach(function(p) { if (rnum && p.num === rnum) rp = p; });
							var rtxt = rp
								? ('/dev/' + rp.part + ' 现在 ' + (rp.fs_mb || '?') + ' MiB（分区 ' + rp.size_mb + ' MiB）')
								: ('/dev/' + d.last_part + ' 现在 ' + (d.last_fs_mb || '?') +
									' MiB（分区 ' + d.last_size_mb + ' MiB）');
							ui.addNotification(null, E('p', {},
								'文件系统扩容完成：' + rtxt + ' —— 现在可以重启进正式系统看 df /overlay'), 'info');
							self.renderStatus();
						} else if (op === 'grow' && d) {
							self.growDone = true;
							ui.addNotification(null, E('p', {},
								'分区调整完成：/dev/' + d.last_part + ' 现在 ' + d.last_size_mb + ' MiB，' +
								'盘尾还剩 ' + (d.free_mb / 1024).toFixed(1) + ' GiB —— 现在可以安全重启了'), 'info');
							self.renderStatus();
						} else if (op === 'partadd' && d) {
							ui.addNotification(null, E('p', {},
								'新分区已新建并格式化 ext4（-I ' + (self.inodeVal || '4096') + '）—— 剩余 ' +
								(d.free_mb / 1024).toFixed(1) + ' GiB 未分配'), 'info');
						} else if (op === 'partdel' && d) {
							ui.addNotification(null, E('p', {},
								'分区已删除，空间已回收 —— 现在剩余 ' + (d.free_mb / 1024).toFixed(1) + ' GiB 未分配'), 'info');
						}
					});
				} else if (st.exit && st.exit !== '0' && st.exit !== '-') {
					self.growPending = false;
					self.growDone = false;
					self.renderStatus();
					if (op === 'grow') {
						ui.addNotification(null, E('p', {},
							'分区调整没有完成（退出码 ' + st.exit + '）—— 不会强行重启；看下面日志，' +
							'可在下面重新指定大小再试'), 'warning');
					} else if (op === 'partadd') {
						ui.addNotification(null, E('p', {},
							'新建分区没有完成（退出码 ' + st.exit + '）—— 看下面日志（分区可能已建好但没格式化）'), 'warning');
					} else if (op === 'partdel') {
						ui.addNotification(null, E('p', {},
							'删除分区没有完成（退出码 ' + st.exit + '）—— 看下面日志'), 'warning');
					} else {
						self.setDiag('上一次操作失败（退出码 ' + st.exit + '）—— 看下面的日志尾部');
					}
				}
			}
		}).catch(function(e) {
			self.setDiag('进度查询失败：' + errText(e) + '（页面其它功能不受影响）');
		}).then(function() {
			self.pollBusy = false;
		});
	},

	handleRefresh: function() {
		var self = this;
		// v0.6.10：先让内核重读分区表（dd 完整盘镜像后 sysfs 还是旧表，不重读就永远看到旧分区），
		// 再去拿磁盘列表 / 空间。重读失败（盘上还有挂载）也不拦着，下面 space 会标 stale 提示。
		// v0.6.11：后端现在只重读「内核表和磁盘表确实不一样」的盘、每块盘 5 秒超时，所以这里给
		// 重读 20 秒 / 列表 12 秒（以前都是 8 秒 —— 一慢就 catch 成「0 块磁盘」，把人吓一跳）；
		// 而且**照实报**：重读了哪几块、几块还是旧表、列表到底有没有读出来。
		self.rereadInfo = null;
		return execT([ 'reread', 'all' ], 20000)
			.then(function(r) { self.rereadInfo = parseJSON(r.stdout, null); })
			.catch(function() { self.rereadInfo = null; })
			.then(function() { return self.load(); })
			.then(function(data) {
				self.disks = (data && data[0]) || [];
				self.status = (data && data[1]) || {};
				self.sel = null;
				self.spaceMap = {};
				self.renderDisks();
				self.renderStatus();
				if (self.listErr) {
					ui.addNotification(null, E('p', {}, '重新扫描失败：' + self.listErr +
						'（不是没有盘，是列表没读出来）—— 点「重新扫描磁盘」重试，或在命令行跑 g68-install diag'), 'error');
				} else {
					var ri = self.rereadInfo || {};
					var msg = '已重新扫描：' + self.disks.length + ' 块磁盘';
					if (ri && ri.reread > 0)
						msg += '（已让内核重读 ' + ri.reread + ' 块盘的分区表）';
					else if (ri && ri.need === 0)
						msg += '（分区表本来就一致，没动内核）';
					if (ri && ri.stale > 0)
						msg += '；还有 ' + ri.stale + ' 块盘内核表没能重读（盘上还有挂载/占用？重启一次最稳）';
					msg += '；U 盘镜像在后台再扫一遍，扫完自动列出来';
					ui.addNotification(null, E('p', {}, msg), ri && ri.stale > 0 ? 'warning' : 'info');
				}
				// 镜像扫描不 await：先让磁盘列表出来，扫盘在后台做
				self.scanImages(false);
			});
	},

	handleInstall: function() {
		var self = this, dev = this.sel;
		if (!dev) {
			ui.addNotification(null, E('p', {}, '先在上面选一块磁盘'), 'warning');
			return Promise.resolve();
		}
		var d = this.disks.filter(function(x) { return x.dev === dev; })[0] || {};

		return ui.showModal('确认擦除 /dev/' + dev, [
			E('p', {}, '以下操作会整盘擦除 /dev/' + dev + '（' + (d.desc || '') + '），数据不可恢复。'),
			E('ul', {}, [
				E('li', {}, '新分区表: GPT'),
				E('li', {}, 'p1 256 MiB ext4 /boot（extlinux.conf + Image + dtb）'),
				E('li', {}, 'p2 剩余 ext4 /（本应急系统 rootfs）')
			]),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, '返回（不做任何改动）'),
				' ',
				E('button', {
					'class': 'btn cbi-button-negative',
					'click': ui.createHandlerFn(self, function() {
						ui.hideModal();
						return self.startInstall(dev);
					})
				}, '确认擦除并安装')
			])
		]);
	},

	startInstall: function(dev) {
		var self = this;
		this.lastOp = 'install';
		ui.addNotification(null, E('p', {}, '已开始安装 /dev/' + dev + '，进度看下面'), 'info');
		return execT([ 'install', dev, '--bg' ], 15000).then(function() {
			return self.pollStatus();
		}).catch(function(e) {
			ui.addNotification(null, E('p', {}, '启动安装失败: ' + errText(e)), 'error');
			self.setDiag('启动安装失败：' + errText(e));
		});
	},

	// v0.6.5：镜像来源只有「镜像地址」输入框这一个地方（http:// 链接 或 本地全路径）。
	// 下拉框选中会自动填进这一格，所以这里**只读 srcInput**；imgSelect 仅作兜底。
	imageSource: function() {
		var v = (this.srcInput && this.srcInput.value || '').trim();
		if (v) return v;
		return (this.imgSelect && this.imgSelect.value || '').trim();
	},

	// 填完本地路径核对一下在不在、多大（只读 stat，不读文件内容；5 秒超时当查不到）
	probePath: function() {
		var self = this;
		var p = (this.srcInput && this.srcInput.value || '').trim();
		if (!this.srcNote) return Promise.resolve();
		if (!p) { this.srcNote.textContent = ''; return Promise.resolve(); }
		if (/^https?:\/\//i.test(p)) {
			this.srcNote.textContent = '（http 链接）';
			return Promise.resolve();
		}
		if (p.charAt(0) !== '/') {
			this.srcNote.textContent = '（既不是 http:// 链接，也不是以 / 开头的本地全路径）';
			return Promise.resolve();
		}
		this.srcNote.textContent = '（核对中…）';
		return execT([ 'probe', p ], 5000).then(function(r) {
			var d = parseJSON(r.stdout, null);
			if (!d) throw new Error('probe 返回的不是 JSON');
			if (d.exists) {
				self.srcNote.textContent = '（本地文件存在，' + d.size_mb + ' MiB）';
			} else {
				self.srcNote.textContent = '（⚠ 板子上找不到这个文件 —— 路径/挂载点再看一下，或点「重新扫描镜像」）';
			}
		}).catch(function(e) {
			self.srcNote.textContent = '（核对失败：' + errText(e) + '）';
		});
	},

	handleImage: function() {
		var self = this, dev = this.sel;
		if (!dev) {
			ui.addNotification(null, E('p', {}, '先在第 1 步选一块目标磁盘'), 'warning');
			return Promise.resolve();
		}
		var src = this.imageSource();
		if (!src) {
			ui.addNotification(null, E('p', {}, '镜像来源没填：在「镜像地址」里写 http:// 链接或本地全路径（也可以从下拉框选一个）'), 'warning');
			return Promise.resolve();
		}
		var isUrl = /^https?:\/\//i.test(src);
		var kind = isUrl ? 'http 链接' : (src.charAt(0) === '/' ? '本地文件' : '⚠ 既不是 http:// 也不是 / 开头，写盘会失败');

		return ui.showModal('确认整盘写入 /dev/' + dev, [
			E('p', {}, '下面把镜像整盘 dd 到 /dev/' + dev + '，该盘所有数据/分区表都会被覆盖。'),
			E('p', {}, [ E('strong', {}, '镜像来源：'), E('code', {}, src), E('span', {}, '  （' + kind + '）') ]),
			E('p', { 'class': 'cbi-map-descr' },
				'写入完成后按镜像自带的引导方式启动；若该镜像没有 U-Boot 可识别的引导配置，' +
				'就要靠它自己的内核/引导（extlinux.conf / boot.scr）—— 写完后点「重启进入新系统」试。'),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, '返回（不做任何改动）'),
				' ',
				E('button', {
					'class': 'btn cbi-button-negative',
					'click': ui.createHandlerFn(self, function() {
						ui.hideModal();
						return self.startImage(src, dev);
					})
				}, '确认整盘写入')
			])
		]);
	},

	startImage: function(src, dev) {
		var self = this;
		this.lastOp = 'image';
		ui.addNotification(null, E('p', {}, '已开始写镜像到 /dev/' + dev), 'info');
		return execT([ 'image', src, dev, '--bg' ], 15000).then(function() {
			return self.pollStatus();
		}).catch(function(e) {
			ui.addNotification(null, E('p', {}, '启动写镜像失败: ' + errText(e)), 'error');
			self.setDiag('启动写镜像失败：' + errText(e));
		});
	},

	handleReboot: function() {
		var st = this.status || {};
		// v0.6.8：后台还在跑（尤其是扩容 e2fsck/resize2fs）时，重启按钮不该出现；
		//   万一被点到也直接拒绝，绝不「强行重启」。
		if (st.running || this.growPending || this.partPending) {
			ui.addNotification(null, E('p', {},
				'后台任务还在跑（扩容 / 新建分区中），现在不能重启 —— 等它完成，页面底部那个重启按钮会自动变回可点'), 'warning');
			return Promise.resolve();
		}
		return ui.showModal('重启', [
			E('p', {}, '确认重启？重启不会自动发生，只有点「确认重启」才会。重启后 SPI 里的应急系统仍然在，U-Boot 会先试 U 盘 / eMMC / NVMe。'),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, '先不重启'),
				' ',
				E('button', {
					'class': 'btn cbi-button-action important',
					'click': ui.createHandlerFn(this, function() {
						ui.hideModal();
						return fs.exec('/sbin/reboot', []).catch(function(e) {
							ui.addNotification(null, E('p', {}, '重启失败: ' + errText(e)), 'error');
						});
					})
				}, '确认重启')
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
