# 端口表（SPI 应急系统 · OpenWrt + LuCI）

实现 = `device/spi-luci`（OpenWrt 24.10 rootfs + LuCI + ttyd）。
（A 方案 / Alpine 最小 initramfs 已于 2026-12-26 停止维护并删除，存档 tag `spi-fallback-v0.6`。）

| 端口 | 谁在听 | 说明 |
|---|---|---|
| **80** | `uhttpd` → **LuCI** | 主入口，浏览器直接开 `http://<板子IP>/`，不带后缀。侧栏「系统安装」「命令行」 |
| **8081** | `ttyd` → **命令行**（`/bin/login`） | 备用口；LuCI「命令行」页的 iframe 也指它 |
| 串口 | UART2 1500000 8-N-1 | 网口不通时的最后兜底 |

约定：

- **不占用 7681/7682**（历史端口，已取消）。
- 无 DHCP 服务器时兜底 `192.168.99.99/24` + 自带 dnsmasq（池 `192.168.99.100-200`）。
- root 口令**默认为空**（v0.6.2 起；账号 `root`、密码栏留空直接登录）；要用口令时构建期设 `G68_ROOT_PASS`。

改端口要动的地方（防止只改一处）：

| 文件 | 内容 |
|---|---|
| `device/spi-luci/files/etc/config/uhttpd` | `listen_http '0.0.0.0:80'` / `'[::]:80'` |
| `device/spi-luci/files/etc/config/ttyd` | `option port '8081'` |
| `device/spi-luci/files/www/luci-static/resources/view/g68/shell.js` | iframe `http://<host>:8081/` |
| `device/spi-luci/files/etc/init.d/g68-fallback` | 启动日志打印的 URL |
| `device/spi-luci/files/etc/banner`、`files/init` | 说明文字 |
| `device/spi-luci/verify-luci.py` | 端口锚点断言：`0.0.0.0:80` / `[::]:80` / ttyd `8081`（CI 守卫） |
