# AdGuard Home for LuCI

## 安装

适用于 x86_64 的 OpenWrt / ImmortalWrt 25.12 及以上（APK）。安装会停用系统自带的 AdGuard Home 服务。

1. 将[签名公钥](https://terrytyc.github.io/luci-app-adguardhome/public-key.pem)保存到路由器的 `/etc/apk/keys/terrytyc-adguardhome.pem`。
2. 下载[完整版 APK](https://github.com/terrytyc/luci-app-adguardhome/releases/latest)（`*-full.apk`，含核心和中文），在 LuCI 软件包管理器上传安装。
3. 打开 **服务 → AdGuard Home**，设置管理密码，选择模式并启用。

[软件源安装](docs/install.md) · [离线安装](scripts/offline/README.md)

## DNS 集成模式

- **作为 dnsmasq 上游（默认）**　dnsmasq 将默认查询转给 AdGuard Home。

  使用 PassWall / PassWall2 时，将直连 DNS 设为「自动」，并在本插件勾选「Passwall直连DNS联动」。直连查询交给 AdGuard Home 过滤和解析。停用服务或检测到核心故障时，分流插件按原有逻辑自动选择直连 DNS，核心恢复后再切回。代理 DNS 不变。

- **重定向 53 端口**　将局域网 TCP/UDP 53 请求转给 AdGuard Home，可能与分流规则冲突。
- **无**　自行配置 DNS，插件不改动 dnsmasq 和防火墙。

## 运行模式

- **本地（默认）**　直接读写磁盘，占用内存较少。
- **内存**　启动时将 `data` 复制到内存，可定时或手动回写到持久目录下的 `data`。正常停止或重启服务时也会回写。断电会丢失未回写的改动。
