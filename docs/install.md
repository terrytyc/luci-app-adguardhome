# 软件源安装

如已安装旧插件 `luci-app-adguardhome`，先停服回写、备份数据，再卸载旧插件和中文包。

通过 SSH 在路由器上执行以下命令，安装轻量版和中文包。

```sh
(
  set -e
  mkdir -p /etc/apk/keys /etc/apk/repositories.d
  key=$(mktemp)
  trap 'rm -f "$key"' EXIT
  wget -O "$key" https://terrytyc.github.io/luci-app-adguardhome/public-key.pem
  echo "c9ce1f37a110ad98e2e6f67a4a4a4c6473919286cddb0790d0c8692d2f43a525  $key" | sha256sum -c -
  cp "$key" /etc/apk/keys/terrytyc-adguardhome.pem
  feed='https://terrytyc.github.io/luci-app-adguardhome/packages/packages.adb'
  list=/etc/apk/repositories.d/customfeeds.list
  if grep -Fqx "@terrytyc $feed" "$list" 2>/dev/null; then
      sed -i '\|^@terrytyc https://terrytyc\.github\.io/luci-app-adguardhome/packages/packages\.adb$|d' "$list"
  fi
  if ! grep -Fqx "$feed" /etc/apk/repositories.d/*.list 2>/dev/null; then
      printf '%s\n' "$feed" >> "$list"
  fi
  apk update
  apk add --upgrade luci-app-adguardhome-manager luci-i18n-adguardhome-manager-zh-cn
)
```

首次安装后，打开 **服务 → AdGuard Home → 核心管理** 安装官方核心，设置管理密码后启用。
