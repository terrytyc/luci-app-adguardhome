# AdGuard Home 离线安装

适用于装有 LuCI、dnsmasq、fw4 和 APK 的 OpenWrt 或 ImmortalWrt 25.12 x86_64。先从可信发布页核对压缩包的 SHA-256，再解压到独立目录，进入目录以 root 运行 `sh install.sh`。主包和中文包使用项目签名，附加依赖来自固定的 OpenWrt 25.12.0 版本，脚本仅使用临时本地软件源。如果系统的 ABI 或基础依赖不匹配，先从相应固件源安装匹配的依赖。不要强制覆盖系统包。

首次安装会在本地验证并安装官方 1.0.3 核心，已有可信受管核心会保留。默认关闭服务，进入 LuCI 的“服务 → AdGuard Home”设置密码并确认 DNS 模式后启用。升级现有管理器请使用正式签名软件源。安装前请备份配置和数据，移除旧版 LuCI 插件。独立安装的旧核心服务会被停用。

官方核心归档保留上游签名和许可文件。依赖来自 OpenWrt 签名软件源，实际版本见 `packages/` 下的文件名，最低版本见[项目](https://github.com/terrytyc/luci-app-adguardhome)同版源码中的 `scripts/openwrt-deps.sh`。
