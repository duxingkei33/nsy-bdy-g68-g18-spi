'use strict';
'require view';

// 命令行页：把 ttyd（8081）内嵌进来，这样 80 端口一个入口点几下就到处能去
return view.extend({
	render: function() {
		var host = window.location.hostname || '192.168.99.99';
		var url = 'http://' + host + ':8081/';

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, '命令行 · ttyd'),
			E('div', { 'class': 'cbi-map-descr' },
				'浏览器里的 shell（ttyd，端口 8081）。登录账号 root，密码为空（留空直接回车）；' +
				'串口 UART2 1500000 8-N-1 也能用（安装向导菜单里选 shell）。'),
			E('p', {}, [
				E('a', { 'href': url, 'target': '_blank', 'class': 'cbi-button cbi-button-neutral' }, '在新窗口打开命令行')
			]),
			E('iframe', {
				'src': url,
				'style': 'width:100%; height:75vh; border:1px solid #888; border-radius:6px; background:#000'
			})
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
