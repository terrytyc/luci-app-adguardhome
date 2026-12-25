# AdGuard Home for LuCI

随时待命，评估需求、修复 Bug！觉得好用的话，赏一颗星星吧 ⭐

[主要特性](#主要特性) · [安装插件](#安装) · [离线安装](scripts/offline/README.md) · [DNS 集成模式](#dns-集成模式) · [运行模式](#运行模式)

<a name="主要特性"></a>

## 1. 主要特性

- **PassWall / PassWall2 联动**　启用联动后，AdGuard Home 启停或异常退出时，插件会按需通知分流服务重选直连 DNS。
- **DNS 查询重试**　在 dnsmasq 上游模式下，若核心重启前后端口不变，插件可自动重试本机发往核心的 UDP 查询，减少解析超时。
- **内存运行与在线回写**　查询日志和统计数据可写入内存，减少闪存写入。手动或定时回写到持久目录时，服务照常运行。
- **官方核心独立管理**　支持签名校验、定时更新和版本回滚。即使服务已停用，也能按计划检查或更新核心。
- **YAML 校验与恢复**　在 LuCI 中直接编辑配置，应用前自动校验，应用失败时尝试恢复原配置和运行状态。

<a name="安装"></a>
<a name="1-安装"></a>

## 2. 安装

适用于 x86_64 的 OpenWrt / ImmortalWrt 25.12 及以上（APK）。安装时会停用系统自带的 AdGuard Home 服务。

> 已安装旧插件 `luci-app-adguardhome` 的用户，请先停服回写、备份数据，再卸载旧插件和中文包。

### 2.1 添加签名公钥（二选一）

已添加本项目公钥的设备可跳过此步。

- **LuCI 上传**　下载[签名公钥](https://terrytyc.github.io/luci-app-adguardhome/public-key.pem)，改名为 `terrytyc-adguardhome.pem`，在 **系统 → 文件管理器** 中上传到 `/etc/apk/keys/`。

- **SSH 下载**　在路由器上执行以下命令。

  ```sh
  wget -O /etc/apk/keys/terrytyc-adguardhome.pem https://terrytyc.github.io/luci-app-adguardhome/public-key.pem
  ```

### 2.2 安装插件（三选一）

- **手动上传（完整版）**　下载[完整版 APK](https://github.com/terrytyc/luci-app-adguardhome/releases/latest)（`*-full.apk`，含核心和中文包），在 **系统 → 软件包 → 上传软件包** 中安装。

- **LuCI 软件源（轻量版）**　打开 **系统 → 软件包 → 配置 apk**，在 `customfeeds.list` 末尾另起一行添加以下地址。已有该地址请勿重复添加。

  ```text
  https://terrytyc.github.io/luci-app-adguardhome/packages/packages.adb
  ```

  保存后点击 **更新列表**，安装 `luci-app-adguardhome-manager` 和 `luci-i18n-adguardhome-manager-zh-cn`。

- **SSH 软件源（轻量版）**　已添加软件源时只执行第二行。

  ```sh
  echo 'https://terrytyc.github.io/luci-app-adguardhome/packages/packages.adb' > /etc/apk/repositories.d/terrytyc-adguardhome.list
  apk update && apk add --upgrade luci-app-adguardhome-manager luci-i18n-adguardhome-manager-zh-cn
  ```

### 2.3 首次启用

- **安装核心**　轻量版首次使用时，进入 **服务 → AdGuard Home → 核心管理** 安装核心。完整版可跳过。
- **选择模式**　在 **服务 → AdGuard Home** 中选择 [DNS 集成模式](#dns-集成模式)和[运行模式](#运行模式)。
- **修改密码并启用**　默认模板的 Web 管理界面用户名和密码均为 `admin`，请先在 LuCI 中修改密码，再启用服务。已有配置沿用原账号和密码。

<a name="2-模式说明"></a>

## 3. 模式说明

<a name="dns-集成模式"></a>
<a name="21-dns-集成模式"></a>

### 3.1 DNS 集成模式

- **作为 dnsmasq 上游（默认）**　dnsmasq 将默认查询转给 AdGuard Home。

  **PassWall / PassWall2 联动**　将直连 DNS 设为「自动」，在本插件勾选「Passwall直连DNS联动」。AdGuard Home 启停或出现故障时，插件会按需通知分流服务重新选择直连 DNS，避免继续使用失效的上游地址导致解析失败。

- **重定向 53 端口**　将局域网 TCP/UDP 53 请求转给 AdGuard Home，可能与分流规则冲突。
- **无**　自行配置 DNS，插件不改动 dnsmasq 和防火墙。

<a name="运行模式"></a>
<a name="22-运行模式"></a>

### 3.2 运行模式

- **本地（默认）**　直接读写磁盘，占用内存较少。
- **内存**　启动时将 `data` 复制到内存，可定时或手动回写到持久目录下的 `data`。正常停止或重启服务时也会回写。断电会丢失未回写的改动。
