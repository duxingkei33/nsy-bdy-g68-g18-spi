'use strict';
'require view';
'require fs';
'require ui';
'require poll';

var EXEC = '/usr/sbin/g68-install';

function parseJSON(s, dflt) {
	try { return JSON.parse(s); } catch (e) { return dflt; }
}

return view.extend({
	disks: [],
	status: {},
	sel: null,

	load: function() {
		return Promise.all([
			fs.exec(EXEC, [ 'list' ]).then(function(r) { return parseJSON(r.stdout, []); }),
			fs.exec(EXEC, [ 'status' ]).then(function(r) { return parseJSON(r.stdout, {}); })
		]);
	},

	render: function(data) {
		this.disks = (data && data[0]) || [];
		this.status = (data && data[1]) || {};
		this.sel = null;

		this.diskBox = E('div', {});
		this.statusBox = E('div', {});

		var out = E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, '系统安装 · G68 应急系统'),
			E('div', { 'class': 'cbi-map-descr' },
				'把本应急系统装到 U 盘 / NVMe / eMMC，装完 U-Boot 会按 usb → mmc0 → nvme 自动从盘上引导；' +
				'也可以把现成的 .img（OpenWrt / iStoreOS 类）整盘写进去。'),
			E('div', { 'class': 'alert-message warning' },
				'⚠ 安装会整盘擦除所选磁盘，数据不可恢复。必须点「确认擦除」才会真的动盘。'),

			E('h3', {}, '第 1 步 · 选目标磁盘'),
			this.diskBox,
			E('p', {}, E('button', {
				'class': 'cbi-button cbi-button-neutral',
				'click': ui.createHandlerFn(this, 'handleRefresh')
			}, '重新扫描磁盘')),

			E('h3', {}, '第 2 步 · 安装'),
			E('p', {},
				'分区方案：GPT（p1 256MiB /boot + p2 剩余容量 /），ext4 格式化，' +
				'内核与 dtb 从 SPI flash 的 FIT 里按偏移取（带 sha256 校验），写 fstab + extlinux.conf。' +
				'SPI 里的系统不动，留作兜底。'),
			E('p', {}, E('button', {
				'class': 'cbi-button cbi-button-action important',
				'click': ui.createHandlerFn(this, 'handleInstall')
			}, '安装到选中磁盘…')),

			E('h3', {}, '进度 / 日志'),
			this.statusBox
		]);

		this.renderDisks();
		this.renderStatus();
		poll.add(L.bind(this.pollStatus, this), 3);
		return out;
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

		var line = st.running ? ('正在安装: ' + (st.progress || '…'))
			: (st.exit && st.exit !== '0' && st.exit !== '-' ? ('上次失败，退出码 ' + st.exit) : (st.exit === '0' ? '完成' : '空闲'));

		box.appendChild(E('p', {}, line));
		box.appendChild(E('pre', {
			'style': 'max-height:22em; overflow:auto; padding:.6em; background:#111; color:#ddd; font-size:12px'
		}, st.log_tail || '(暂无日志)'));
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
			self.sel = null;
			self.renderDisks();
			ui.addNotification(null, E('p', {}, '已重新扫描：' + self.disks.length + ' 块磁盘'), 'info');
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
		ui.addNotification(null, E('p', {}, '已开始安装 /dev/' + dev + '，进度看下面日志'), 'info');
		return fs.exec(EXEC, [ 'install', dev, '--bg' ]).then(function(r) {
			return self.pollStatus();
		}).catch(function(e) {
			ui.addNotification(null, E('p', {}, '启动安装失败: ' + (e && e.message ? e.message : e)), 'error');
		});
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
