# AdGuard Home for LuCI

随时待命评估需求、修复bug！觉得好用给个小星星吧！！！

DNS、配置、日志，在路由器里一处管理。

给官方 AdGuard Home 配上顺手的 LuCI 界面：切换 DNS 模式、编辑 YAML、查看运行日志，也能把 data 放进内存，减少持久存储写入。核心仍用官方包，插件通过 APK 软件源更新。

[下载安装](#-安装) · [版本记录](https://github.com/terrytyc/luci-app-adguardhome/releases) · [反馈问题](https://github.com/terrytyc/luci-app-adguardhome/issues)

## ✨ 主要功能

- **三种 DNS 模式**：不接管、作为 dnsmasq 上游、重定向 53 端口。监听端口从 YAML 读取，改端口不用再改一遍插件设置。
- **data 可选内存运行**：主程序和 YAML 留在持久目录，只有 data 进入内存。支持定时、手动回写，回写不重启服务。
- **直接编辑 YAML**：语法高亮、行号、未保存提醒，保存前校验。大文件自动使用轻量文本显示。“载入模板”只替换编辑内容，确认保存后才生效。
- **日志分开看**：核心日志和插件日志独立展示，最新记录在上，支持折叠和换行。插件只记录启停、配置应用、回写等关键事件。
- **管理入口更省事**：按 YAML 生成 HTTP / HTTPS 管理地址，也能直接修改 AdGuard Home 登录账号或密码。

纯 LuCI JavaScript + ucode RPC，无 Lua、无 CBI。不替换官方核心或服务文件，也不另做核心更新器。

## 🚀 安装

适用于使用 **APK 的 OpenWrt / ImmortalWrt 25.12 及以上固件**，要求 LuCI ≥ 23.05、fw4。不提供 IPK。

软件源只提供本插件和中文翻译，均为 `noarch`；核心及依赖仍从固件官方源安装。

通过 SSH 执行以下命令安装，已安装时会更新插件及翻译：

```sh
mkdir -p /etc/apk/keys /etc/apk/repositories.d
wget -O /etc/apk/keys/terrytyc-adguardhome.pem \
  https://terrytyc.github.io/luci-app-adguardhome/public-key.pem || exit 1
feed='@terrytyc https://terrytyc.github.io/luci-app-adguardhome/packages/packages.adb'
grep -qxF "$feed" /etc/apk/repositories.d/customfeeds.list 2>/dev/null || \
  printf '%s\n' "$feed" >> /etc/apk/repositories.d/customfeeds.list
apk update
apk add --upgrade luci-app-adguardhome@terrytyc luci-i18n-adguardhome-zh-cn@terrytyc
```

打开 LuCI → **服务 → AdGuard Home**，勾选启用并保存应用。全新安装默认关闭，不会立即接管 DNS。
默认管理账号为 `admin / admin`，管理端口为 HTTP `3000`，DNS 端口为 `53335`，HTTPS 默认关闭。可在设置页修改 AdGuard Home 登录账号或密码。
`@terrytyc` 指定使用本项目软件源，避免同名包被其他源替换。软件源和 APK 均有签名；导入上述公钥后，也可上传 Release 中的 APK 安装，无需 `--allow-untrusted`。保留配置升级固件时，请将 `/etc/apk/keys/terrytyc-adguardhome.pem` 加入 `/etc/sysupgrade.conf`，一并保留公钥。

## 🧭 DNS 模式

| 模式 | 工作方式 |
| --- | --- |
| 无（`none`） | 不接管 dnsmasq 或防火墙，适合自行安排 DNS 流程；AdGuard Home 可直接监听 53。 |
| 作为 dnsmasq 上游（`dnsmasq-upstream`） | dnsmasq 保留 53 端口，将请求交给 AdGuard Home。新模板默认使用此模式。 |
| 重定向 53 端口（`redirect`） | 使用 fw4，把路由器收到的 53 端口 DNS 请求转到 AdGuard Home。 |

后两种模式要求 AdGuard Home 监听端口不是 53；`53335` 只是模板默认值，实际以 YAML 为准。

上游模式仅支持一个 dnsmasq 实例，保留条件转发；已有普通上游或全域转发规则时会拒绝接管。模式切换和停用只撤销插件创建的接管项，并恢复相关设置；撤销失败时保留核心运行，修正问题后可重试。

概览中的 DNS“就绪”表示接管配置与核心监听匹配，不等同于外网解析测试或实时防火墙检查。

启用服务后，即使 DNS 模式选“无”且定时回写设为 `0`，插件也会监测查询日志占用的空间。关闭定时回写仍可手动回写，正常停止时也会回写。通过 SSH 修改 UCI 后，请执行 `/etc/init.d/AdGuardHome reload` 应用设置。

## 💾 内存运行

开启后，插件把持久目录中的 data 载入 RAM，再挂载到原来的 `<工作目录>/data`。**主程序、YAML 和 UCI 工作目录路径都不变。** APK 会自动安装 `rsync` 依赖。

开启前会估算文件大小和内存余量，并检查持久目录的写权限。RAM 准备失败且可安全回退时，会改用磁盘。实际存储模式以概览为准。

- 默认每 **60 分钟**回写，可设为 1–10080 分钟；`0` 关闭定时回写。
- “立即回写”只处理当前运行的 data，不应用页面中尚未保存的设置。
- 定时、手动和停止时均使用 `rsync` 按内容做块级增量回写。相同内容跳过，改动的文件复用相同数据块，只原位写入差异，新增文件完整写入。比较仍需读取内容，实际写入量取决于变化位置及文件系统。回写会拒绝有硬链接风险的文件，并要求 `rsync` 对写入的文件执行 `fsync`。
- 定时和手动回写不重启核心或 DNS 服务。除下述空间保护外，在线回写保留持久 data 中的额外文件。正常停止、重启时会在核心退出后回写，成功后再清理失效副本并卸载内存目录。回写失败时保留现场以便重试。
- 回写排除 `data/filters/.<数字规则 ID>.txt<数字随机后缀>` 下载临时文件，保留其他隐藏文件和目录。停服回写成功后清理遗留的规则下载副本。只有能确认 YAML 未引用规则且同名正式文件不存在时，才清理 `filters/<数字 ID>.txt.old`。配置不可读或引用不明确时保留旧规则。

断电可能丢失上次回写后的数据。在线复制期间核心仍可能写入，无法保证所有文件处于同一时刻的状态。需要更稳妥的数据持久性时，建议保持默认的磁盘模式。

### 查询日志空间保护

插件用独立的 procd 进程检查运行中核心的日志，每轮检查后等待 15 秒，不等待回写、升级或服务操作的全局锁。RAM 模式下，持久副本仍由原监控进程在回写锁内检查，避免与 rsync 同时修改目标文件。**空间充足时不清理，不设单文件大小上限。** 默认日志在 `<工作目录>/data`，常与 `/root` 共用一个分区。自定义 `querylog.dir_path` 时，按日志所在文件系统判断。

- 分区预留总容量的 8%，最少 1 MiB，最多 128 MiB。日志在内存中时还检查系统 `MemAvailable`，预留总内存的 12.5%，最多 64 MiB。
- 余量不足先删除轮转日志 `querylog.json.1`，重新检查后仍不足才删除当前 `querylog.json`。核心下次写入时会重新创建文件。只处理核心用户拥有的普通单链接日志文件，保留数据库和规则。
- RAM 回写前会保守估算数据库、规则和查询日志的增长量，不提前抵扣预计缩小或删除的文件。停服后若稀疏文件可能导致估算过高，会在空间不足时再核对实际内容。空间不足先清持久分区上的轮转副本，腾出空间后继续回写当前日志和其他数据。本轮不重新填入刚清理的副本。仍不足才清当前日志副本。清理记录可在插件日志中查看。无法确定日志路径时保留文件，按普通文件估算空间。
- 清理后空间仍不足，或分区空间检查超过 8 秒，本轮回写会在复制前中止。停服时也会保留 RAM 数据和挂载。请保持设备通电，腾出空间后再重试回写或停服。

请使用核心生成的标准 YAML 和可直接访问的绝对目录。符号链接、复杂转义或不明确的路径可能无法自动清理。空间预估基于检查时的文件状态。并发写入、文件系统额外开销或其他程序突然占满空间仍可能导致写入失败。

## ⚙️ 配置与管理

日常操作都在“设置、运行日志、YAML 配置”三个页签中，入口为 `/admin/services/adguardhome`。

工作目录默认是 `/etc/AdGuardHome`，YAML 固定为目录下的 `AdGuardHome.yaml`，修改工作目录时自动同步配置路径。可选择其他持久目录，但须使用可写、核心用户可访问的专用绝对路径；不能用 tmpfs / ramfs、符号链接或 `/`、`/etc` 等系统目录，也不会自动放宽共享父目录权限。

使用外部磁盘时，请在 `/etc/config/fstab` 声明挂载目标及设备、UUID 或 LABEL。插件会检查挂载及写入条件，缺盘时不会写入挂载点下面的闪存目录；仍可停用服务或更换目录。禁用的 fstab 条目也保留此检查，没有条目的路径按普通持久目录处理。

保存应用会检查运行状态。运行正常且核心配置未变时，调整回写间隔或 DNS 模式无需重启核心；无修改时也可再次应用，恢复异常状态。

更换工作目录不会搬移旧数据：新目录有 YAML 就使用现有文件，没有则在启用并启动时写入模板，旧目录保留。需要沿用配置与 data 时，请先自行复制。

全新安装后覆盖旧 YAML、升级核心或在编辑器中载入旧模板时，插件会识别核心报告的配置版本不兼容，在隔离的可写目录用当前核心迁移，校验成功后再应用。失败时保留原配置。请通过 LuCI 或 `/etc/init.d/AdGuardHome` 启用服务。

手机、平板和桌面共用同一套编辑器。左侧独立行号栏随正文上下滚动，横向滚动时固定。编辑时只更新变化的高亮行。超过 5000 行、全文超过 131072 字符或单行超过 32768 字符时，正文切换为原生文本显示。字符数按 JavaScript 字符串长度计算。检测到主题样式使高亮错位时也会切换，保留行号、草稿、选区和滚动位置。超长文件只生成可见区域附近的行号。

YAML 草稿只保留在当前页面。未保存时，重新载入、载入模板及离页会提示确认。只有“校验、保存并应用”才写入配置。读取完整 YAML 需要插件写权限，避免只读账号取得密码哈希或内嵌私钥。原先手动停止的服务保存后仍保持停止。

保存前会核对工作目录和文件内容。保存成功后，编辑器还会核对重新读取的路径和核心最终写入的内容摘要。若另一页面已切换目录或改写配置，当前页面将保留草稿并暂停编辑。请先复制需要保留的内容，再从磁盘重新载入。

管理按钮使用 YAML 中的端口：HTTP 沿用访问 LuCI 时的 IP 或域名；HTTPS 使用 YAML 配置的 TLS 域名。

只有一个管理账号时，可修改用户名和密码；多账号时禁止改名，但存在唯一的 `admin` 时仍可单独修改其密码。其他多账号调整请使用 YAML 编辑器。

<details>
<summary>手动配置</summary>

活动配置统一使用 `/etc/config/adguardhome`：

```uci
config adguardhome 'config'
	option enabled '0'
	option config_file '/etc/AdGuardHome/AdGuardHome.yaml'
	option work_dir '/etc/AdGuardHome'
	option verbose '0'

config luci 'luci'
	option redirect 'dnsmasq-upstream'
	option run_from_memory '0'
	option memory_writeback_interval '60'
```

`config` 管理官方核心，`luci` 只保存插件的 DNS、内存及回写选项。`enabled` 是唯一启用开关，`config_file` 由 `work_dir` 同步生成，其他官方选项会保留。

核心由官方 `/etc/init.d/adguardhome` 管理，以官方 `adguardhome` 用户和组运行；通过插件协调启停时使用 `/etc/init.d/AdGuardHome`。两者不是同一个脚本，插件不会替换官方文件。

开机、关机由插件统一协调，官方服务不再独立自启动。网络接口就绪后，插件会按需补启尚未运行的核心，不会因网络变化重启正常运行的核心。 手动停止后，接口变化和证书更新不会擅自重新启动核心。

官方服务被重新勾选自启动后，插件会在下次启动、应用配置、接口就绪或 APK 事务结束时纠正，不额外重启正常运行的核心。

</details>

### 🔒 HTTPS 与证书续期

插件启动时会按当前 HTTPS 配置准备证书访问权限。ACME 签发、续期后，证书内容变化会自动重启核心加载；手动停止后只同步权限，不会重新启动核心。

直接调用官方小写 `/etc/init.d/adguardhome` 会绕过插件的启动前权限准备，请使用 LuCI 或 `/etc/init.d/AdGuardHome`。

目录所属组和读写权限决定能否访问文件；沙箱挂载决定文件是否可见，内存挂载决定 data 的实际存储位置。调整组权限不能替代这些挂载。

### 📦 配置与数据保留

- 安装或升级时识别并停用旧 AdGuard Home 服务，清理残留核心并覆盖插件程序，兼容 `luci-app-AdGuardHome` 包名。保留 YAML、data 和证书，不转换其他插件的配置格式。
- 导入已有官方实例时保留启用状态，以 `none` 模式开始，不接管原 DNS 流程；易失目录中的 YAML 和 data 会导入 `/etc/AdGuardHome`，原目录保留。目标 data 非空时保留，不覆盖、不合并。
- 固件升级保留清单随工作目录同步，包含当前 YAML 和插件 UCI 快照，**不包含整个 data**。

## 版本规则

从 `3.5.1` 起，插件、中文包和 LuCI 概览使用相同的三段式版本号，Git 标签在版本号前加 `v`。已发布的历史版本保留原名。

| 变更范围 | 递增规则 | 示例 |
|---|---|---|
| 修复问题、日常维护、小幅优化 | 第三位加一 | `3.5.1` → `3.5.2` |
| 新功能、较大调整 | 第二位加一，第三位归零 | `3.5.2` → `3.6.0` |
| 重大架构变动、不兼容升级 | 第一位加一，其余归零 | `3.6.0` → `4.0.0` |

历史改动见 [Releases](https://github.com/terrytyc/luci-app-adguardhome/releases)。
