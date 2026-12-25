# AdGuard Home for LuCI

随时待命，评估需求、修复 Bug！觉得好用的话，赏一颗星星吧 ⭐

## 安装

适用于 x86_64 的 OpenWrt / ImmortalWrt 25.12 及以上（APK）。安装会停用系统自带的 AdGuard Home 服务。

1. 下载[签名公钥](https://terrytyc.github.io/luci-app-adguardhome/public-key.pem)，改名为 `terrytyc-adguardhome.pem`，用 LuCI 文件管理器上传到 `/etc/apk/keys/`。
2. 下载[完整版 APK](https://github.com/terrytyc/luci-app-adguardhome/releases/latest)（`*-full.apk`，含核心和中文），在 LuCI 软件包管理器上传安装。
3. 打开 **服务 → AdGuard Home**，选择运行模式和 DNS 集成模式。

首次使用默认模板时，AdGuard Home 管理界面的用户名和密码均为 `admin`。请先在 LuCI 中修改密码，再启用服务。已有配置沿用原账号和密码。

[安装指南（手动上传、LuCI 软件源、SSH）](docs/install.md) · [离线安装](scripts/offline/README.md)

## DNS 集成模式

- **作为 dnsmasq 上游（默认）**　dnsmasq 将默认查询转给 AdGuard Home。

  在 PassWall / PassWall2 中将直连 DNS 设为「自动」，并在本插件勾选「Passwall直连DNS联动」。AdGuard Home 启停或出现故障时，本插件会按需通知分流服务重新选择直连 DNS，避免因沿用失效的上游地址导致解析失败。

- **重定向 53 端口**　将局域网 TCP/UDP 53 请求转给 AdGuard Home，可能与分流规则冲突。
- **无**　自行配置 DNS，插件不改动 dnsmasq 和防火墙。

## 运行模式

- **本地（默认）**　直接读写磁盘，占用内存较少。
- **内存**　启动时将 `data` 复制到内存，可定时或手动回写到持久目录下的 `data`。正常停止或重启服务时也会回写。断电会丢失未回写的改动。
