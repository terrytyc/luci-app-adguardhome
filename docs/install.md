# 安装指南

已装旧插件 `luci-app-adguardhome` 的用户，请先停服回写、备份数据，再卸载旧插件和中文包。

## 1. 添加签名公钥（二选一）

**LuCI**　下载[公钥](https://terrytyc.github.io/luci-app-adguardhome/public-key.pem)，改名为 `terrytyc-adguardhome.pem`，在 **系统 → 文件管理器** 中上传到 `/etc/apk/keys/`。

**SSH**　下载并校验公钥。

```sh
key=$(mktemp) && wget -O "$key" https://terrytyc.github.io/luci-app-adguardhome/public-key.pem &&
echo "c9ce1f37a110ad98e2e6f67a4a4a4c6473919286cddb0790d0c8692d2f43a525  $key" | sha256sum -c - && mv "$key" /etc/apk/keys/terrytyc-adguardhome.pem
```

## 2. 安装插件（三选一）

**手动上传**　下载[完整版 APK](https://github.com/terrytyc/luci-app-adguardhome/releases/latest)（`*-full.apk`，含核心和中文包），在 **系统 → 软件包 → 上传软件包** 中安装。

**LuCI 软件源**　打开 **系统 → 软件包 → 配置 apk**，在 `customfeeds.list` 末尾另起一行添加以下地址。已有该地址请勿重复添加，如有 `@terrytyc` 前缀请去掉。

```text
https://terrytyc.github.io/luci-app-adguardhome/packages/packages.adb
```

保存后点击 **更新列表**，安装 `luci-app-adguardhome-manager` 和 `luci-i18n-adguardhome-manager-zh-cn`。

**SSH 软件源**　已添加软件源时只执行第二行。

```sh
echo 'https://terrytyc.github.io/luci-app-adguardhome/packages/packages.adb' > /etc/apk/repositories.d/terrytyc-adguardhome.list
apk update && apk add --upgrade luci-app-adguardhome-manager luci-i18n-adguardhome-manager-zh-cn
```

通过软件源首次安装轻量版后，请到 **服务 → AdGuard Home → 核心管理** 安装核心。设置管理密码后再启用服务。
