# 端口表（A / B 两套方案一一对应）

A = `device/spi-system`（Alpine 最小 initramfs + ttyd + dialog）
B = `device/spi-luci`（OpenWrt 24.10 rootfs + LuCI + ttyd）

两套是**平替**关系：同一张端口表，同一个 root 口令，同一套安装器（`install_core`），
装完都是同一个 U-Boot `bootstd`（extlinux.conf）引导。换方案不用改使用习惯。

| 端口 | A 方案（Alpine + ttyd） | B 方案（OpenWrt + LuCI） | 说明 |
|---|---|---|---|
| **80** | `ttyd` → **安装向导**（`dialog --mouse`，鼠标可点） | `uhttpd` → **LuCI**（侧栏「系统安装」「命令行」） | 主入口，浏览器直接开 `http://<板子IP>/`，不带后缀 |
| **8081** | `ttyd` → **命令行**（`/bin/sh -l`） | `ttyd` → **命令行**（`/bin/login`） | 备用口；B 里也能从 LuCI「命令行」页点进去 |
| 串口 | TTY UART2 1500000 8-N-1 | 同左 | 网口不通时的最后兜底 |

约定：

- 两套都**不占用 7681/7682**（历史端口，已取消）。
- B 方案 LuCI 页里的「命令行」iframe 指向 `:8081`，与 A 方案的命令行口一致。
- 无 DHCP 服务器时两套都兜底 `192.168.99.99/24` + 自带 dnsmasq（池 `192.168.99.100-200`）。
- root 口令构建期可改（`G68_ROOT_PASS`，默认 `g68rescue`），两套一致。

改端口要动的地方（防止只改一处）：

| 文件 | 内容 |
|---|---|
| `device/spi-system/init` | `ttyd -p 80`（向导）/ `ttyd -p 8081`（命令行）+ 打印的 URL |
| `device/spi-system/verify-sys.py` | 锚点 `ttyd -p 80` / `ttyd -p 8081`（CI 守卫） |
| `device/spi-luci/files/etc/config/uhttpd` | `listen_http '0.0.0.0:80'` / `'[::]:80'` |
| `device/spi-luci/files/etc/config/ttyd` | `option port '8081'` |
| `device/spi-luci/files/www/luci-static/resources/view/g68/shell.js` | iframe `http://<host>:8081/` |
| `device/spi-luci/files/etc/init.d/g68-fallback` | 启动日志打印的 URL |
| `device/spi-luci/files/etc/banner`、`files/init` | 说明文字 |
| `device/spi-system/installer.sh` | dialog 向导标题里的端口提示 |
