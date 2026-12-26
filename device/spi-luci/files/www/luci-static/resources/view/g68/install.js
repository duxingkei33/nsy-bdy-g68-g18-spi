'use strict';
'require view';
'require fs';
'require ui';
'require poll';

var EXEC = '/usr/sbin/g68-install';

function parseJSON(s, dflt) {
	try { return JSON.parse(s); } catch (e) { return dflt; }
}

// meta: { disks: [], status: {}, images: [], imgNote: '', imgScanning: false }
return view.extend({
	disks: [],
	images: [],
	status: {},
	imgNote: null,
	imgScanning: false,
	sel: null,
	urlInput: null,
	imgSelect: null,
	diskBox: null,
	statusBox: null,

	// v0.6.3：load() 里**不再** await 'images' —— 那一步要 mount U 盘 + 扫盘，
	// U 盘文件多时几十秒，rpcd 的 file.exec 默认 120s 一到就 kill 掉进程，
	// 于是整页空白两分钟、最后还显示"没扫到本地镜像"（v0.6.2 真机 bug）。
	// 现在 load 只取快的（磁盘列表 + 进度），镜像扫描放到渲染之后异步做。
	load: function() {
		return Promise.all([
			fs.exec(EXEC, [ 'list' ]).then(function(r) { return parseJSON(r.stdout, []); }).catch(function() { return []; }),
			fs.exec(EXEC, [ 'status' ]).then(function(r) { return parseJSON(r.stdout, {}); }).catch(function() { return {}; })
		]);
	},

	render: function(data) {
		this.disks = (data && data[0]) || [];
		this.status = (data && data[1]) || {};
		this.sel = null;
		this.imgScanning = false;

		this.diskBox = E('div', {});
		this.statusBox = E('div', {});

		this.urlInput = E('input', {
			'type': 'text', 'class': 'cbi-input-text',
			'style': 'width:60%; min-width:22em',
			'placeholder': 'http://192.168.1.10/openwrt-24.10-rockchip-armv8.img.gz'
		});

		this.imgSelect = E('select', { 'class': 'cbi-input-select' });
		this.imgSelect.appendChild(E('option', { 'value': '' }, '正在扫描 U 盘…'));
		this.imgNote = E('span', { 'style': 'margin-left:.6em; opacity:.8' }, '');

		var out = E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, '系统安装 · G68 应急系统'),
			E('div', { 'class': 'cbi-map-descr' },
				'把本应急系统装到 U 盘 / NVMe / eMMC，装完 U-Boot 会按 usb → mmc0 → nvme 自动从盘上引导；' +
				'也可以把现成的 .img（OpenWrt / iStoreOS 类）整盘写进去。'),
			E('div', { 'class': 'alert-message warning' },
				'⚠ 安装会整盘擦除所选磁盘，数据不可恢复。必须点「确认擦除…」才会真的动盘。'),

			E('h3', {}, '第 1 步 · 选目标磁盘'),
			this.diskBox,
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
				'可以用 URL 在线下（仅 http，板子没有 TLS 库），也可以先把镜像拷到 U 盘再选。'),
			E('p', {}, [ E('label', {}, '镜像 URL：'), this.urlInput ]),
			E('p', {}, [ E('label', {}, '或本地文件（U 盘里的）：'), this.imgSelect, this.imgNote ]),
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
				+ '\n本页会把这些分区**只读**挂到 /mnt/media*（不写 U 盘）—— 插上 U 盘后点「重新扫描镜像」即可，'
				+ '**不用刷新整个页面**（页面不会卡住，扫描在后台做，扫到什么就立刻列出来）。'
				+ '\n压缩包会边解压边写盘，不用手工解压。'
				+ '\n**本地文件会先整份拷到内存 /tmp 再写盘**（/tmp 是内存盘，镜像太大时会提示放不下）'
				+ '—— 所以就算你把装着镜像的那块 U 盘自己选成目标盘，也不会边读边写把自己写坏。'
				+ '\n注意：板子只有 http，网上的地址请填 http:// 开头（https 会失败）。'),
			E('p', {}, E('button', {
				'class': 'cbi-button cbi-button-action',
				'click': ui.createHandlerFn(this, 'handleImage')
			}, '把镜像写到选中磁盘…')),

			E('h3', {}, '进度 / 日志'),
			this.statusBox
		]);

		this.renderDisks();
		this.renderStatus();
		poll.add(L.bind(this.pollStatus, this), 3);
		// 先拿上次的缓存秒填下拉框，再后台重扫一遍。两步都不 await，页面立刻可用。
		this.loadCachedImages().then(function() { return this.scanImages(false); }.bind(this));
		return out;
	},

	// ---------- 本地镜像扫描（v0.6.3：不阻塞页面） ----------
	setImgNote: function(text) {
		if (this.imgNote) this.imgNote.textContent = text || '';
	},

	applyImages: function(d, fromCache) {
		var items = (d && d.items) || [];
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

		var note = '找到 ' + items.length + ' 个';
		if (d && d.depth) note += '（深度 ' + d.depth + '）';
		if (d && d.took !== undefined && d.took !== null) note += '，耗时 ' + d.took + 's';
		if (d && d.partial) note += ' · ⚠ 扫描超时被截断，只列了已扫到的（把镜像放 U 盘根目录，或点「深扫 3 层」）';
		if (fromCache) note += ' · 上次结果';
		this.setImgNote(note);
	},

	// 上次扫描的缓存（/tmp/g68-images.json）：秒回，纯为让页面立刻有内容
	loadCachedImages: function() {
		var self = this;
		return fs.exec(EXEC, [ 'images', '--cached' ]).then(function(r) {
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
		return fs.exec(EXEC, deep ? [ 'images', '--deep' ] : [ 'images' ]).then(function(r) {
			var d = parseJSON(r.stdout, null);
			if (!d) throw new Error('g68-install images 返回的不是 JSON');
			self.applyImages(d, false);
		}).catch(function(e) {
			self.setImgNote('扫描失败/超时：' + (e && e.message ? e.message : e) + ' —— 可点「重新扫描镜像」再试');
		}).then(function() {
			self.imgScanning = false;
		});
	},

	renderDisks: function() {
		var box = this.diskBox, self = this;
		while (box.firstChild)
			box.removeChild(box.firstChild);

		if (!this.disks.length) {
			box.appendChild(E('p', {}, '没扫到磁盘（/sys/block 里没有 sd* / nvme*n* / mmcblk*）。' +
				'插上 U 盘或确认 NVMe 识别后再点「重新扫描磁盘」。'));
			return;
		}

		this.disks.forEach(function(d) {
			var radio = E('input', {
				'type': 'radio', 'name': 'g68disk', 'value': d.dev,
				'click': function() { self.sel = d.dev; }
			});
			var plist = (d.parts || []).map(function(p) {
				return p.name + '(' + p.size + (p.fstype ? ',' + p.fstype : '') + ')';
			}).join(' ');

			box.appendChild(E('label', { 'style': 'display:block; margin:.35em 0; cursor:pointer' }, [
				radio,
				E('code', { 'style': 'margin-left:.5em' }, '/dev/' + d.dev),
				E('span', {}, '  ' + d.size_gib + ' GiB · ' + d.model),
				E('div', { 'style': 'margin-left:1.8em; opacity:.75' },
					(d.parts && d.parts.length) ? ('分区: ' + plist) : '空盘/无分区表')
			]));
		});
	},

	renderStatus: function() {
		var box = this.statusBox, st = this.status || {};
		while (box.firstChild)
			box.removeChild(box.firstChild);

		var pct = Math.max(0, Math.min(100, parseInt(st.percent || '0', 10) || 0));
		var line = st.running ? ('正在执行: ' + (st.progress || '…') + '（' + pct + '%）')
			: (st.exit && st.exit !== '0' && st.exit !== '-' ? ('上次失败，退出码 ' + st.exit)
				: (st.exit === '0' ? '上次执行：完成' : '空闲'));

		box.appendChild(E('p', {}, line));
		box.appendChild(E('div', {
			'style': 'height:14px; background:#ddd; border-radius:7px; overflow:hidden; margin:.4em 0'
		}, [
			E('div', {
				'style': 'height:100%; width:' + pct + '%; background:' +
					(st.running ? '#2f7ed8' : (st.exit === '0' ? '#3fa34d' : (st.exit && st.exit !== '-' ? '#c0392b' : '#999'))) +
					'; transition:width .3s'
			})
		]));
		box.appendChild(E('pre', {
			'style': 'max-height:22em; overflow:auto; padding:.6em; background:#111; color:#ddd; font-size:12px'
		}, st.log_tail || '(暂无日志)'));

		if (!st.running && st.exit === '0') {
			box.appendChild(E('p', {}, [
				E('button', {
					'class': 'cbi-button cbi-button-action important',
					'click': ui.createHandlerFn(this, 'handleReboot')
				}, '重启进入新系统')
			]));
		}
	},

	pollStatus: function() {
		var self = this;
		return fs.exec(EXEC, [ 'status' ]).then(function(r) {
			self.status = parseJSON(r.stdout, {});
			self.renderStatus();
		}).catch(function() { /* 忽略：下一轮再试 */ });
	},

	handleRefresh: function() {
		var self = this;
		return this.load().then(function(data) {
			self.disks = (data && data[0]) || [];
			self.status = (data && data[1]) || {};
			self.sel = null;
			self.renderDisks();
			self.renderStatus();
			ui.addNotification(null, E('p', {}, '已重新扫描：' + self.disks.length + ' 块磁盘（U 盘镜像在后台再扫一遍，扫完自动列出来）'), 'info');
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
		ui.addNotification(null, E('p', {}, '已开始安装 /dev/' + dev + '，进度看下面'), 'info');
		return fs.exec(EXEC, [ 'install', dev, '--bg' ]).then(function() {
			return self.pollStatus();
		}).catch(function(e) {
			ui.addNotification(null, E('p', {}, '启动安装失败: ' + (e && e.message ? e.message : e)), 'error');
		});
	},

	handleImage: function() {
		var self = this, dev = this.sel;
		if (!dev) {
			ui.addNotification(null, E('p', {}, '先在第 1 步选一块目标磁盘'), 'warning');
			return Promise.resolve();
		}
		var url = (this.urlInput && this.urlInput.value || '').trim();
		var local = (this.imgSelect && this.imgSelect.value || '').trim();
		var src = url || local;
		if (!src) {
			ui.addNotification(null, E('p', {}, '镜像来源没填：写个 http:// 地址，或选一个本地镜像文件'), 'warning');
			return Promise.resolve();
		}

		return ui.showModal('确认整盘写入 /dev/' + dev, [
			E('p', {}, '下面把镜像整盘 dd 到 /dev/' + dev + '，该盘所有数据/分区表都会被覆盖。'),
			E('p', {}, [ E('strong', {}, '镜像来源：'), E('code', {}, src) ]),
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
		ui.addNotification(null, E('p', {}, '已开始写镜像到 /dev/' + dev), 'info');
		return fs.exec(EXEC, [ 'image', src, dev, '--bg' ]).then(function() {
			return self.pollStatus();
		}).catch(function(e) {
			ui.addNotification(null, E('p', {}, '启动写镜像失败: ' + (e && e.message ? e.message : e)), 'error');
		});
	},

	handleReboot: function() {
		return ui.showModal('重启', [
			E('p', {}, '确认重启？重启后 SPI 里的应急系统仍然在，U-Boot 会先试 U 盘 / eMMC / NVMe。'),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, '先不重启'),
				' ',
				E('button', {
					'class': 'btn cbi-button-action important',
					'click': ui.createHandlerFn(this, function() {
						ui.hideModal();
						return fs.exec('/sbin/reboot', []).catch(function(e) {
							ui.addNotification(null, E('p', {}, '重启失败: ' + (e && e.message ? e.message : e)), 'error');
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
