# 3.9 预研 · PassWall 和 PassWall2 的 DNS 出口实测

**不能向分流核心统一发送客户端 ECS。** 在这两套配置里，Xray 会重建 A 和 AAAA 查询，原有 ECS 消失。部分其他查询却会带着原有 ECS 到达另一个解析器。只看规则名称、网络出站标签或 AGH 是否收到请求，都会漏掉这些差异。

## 测试条件

使用 [PassWall 7b42a31](https://github.com/Openwrt-Passwall/openwrt-passwall/tree/7b42a315d8cf94790cc2f6cac0db530f2ad6e453) 和 [PassWall2 f1d6aab](https://github.com/Openwrt-Passwall/openwrt-passwall2/tree/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0)，两者 Makefile 都是 26.12.1-r1。PassWall 版本与[此前实机记录](runtime-audit-3.8.2.md)相同。本轮未连接任何路由器。OpenWrt 25.12.0 x86_64 根文件系统、dnsmasq 2.91 和 Xray 26.11.9-r2 是实验版本。

- 用真实 Lua、ubus、rpcd 和 UCI 运行未修改的 `helper_dnsmasq.lua add_rule` 与 `util_xray.lua gen_config`。输入为合成分流节点和规则。直接运行生成的 Xray 配置。根文件系统的 dnsmasq 不支持 nftset，因此展开生成的配置目录，仅移除设置地址集合的行，保留全部 DNS 选路规则。
- 两个模拟客户端在私有网络命名空间内用不同 IPv4 地址发 UDP 查询。分流入口为 dnsmasq，`TUN_DNS` 为 Xray 的本地 DNS 入站。本机直连解析器、远程解析器和 TCP 改写目标均由独立本地监听端模拟。仅有回环接口，无外网路由。使用另一进程运行 Xray 作为本机 SOCKS 测试节点。分别记录送入核心的查询和各解析器收到的查询。
- PassWall 使用 dnsmasq 分流，默认 DNS 交给核心，开启直连、代理和中国直连名单。PassWall2 选择直连出站访问远程解析器。两者都禁用本轮所测的 DNS 缓存，关闭 FakeDNS，不启用额外的直连写集合实例。仅替换分流节点的默认出站或设置指定的 ECS 参数。
- 3 种配置 × 2 套软件 × 3 种 ECS 输入 × 2 个客户端 × 7 个域名 × 4 种记录，共 **1008 次串行查询**。断言包括响应状态、答案数、出口、来源、域名、类型和 ECS。全部通过。这里的通过表示观察结果可复现，包括来源丢失和 ECS 转发。

## A 和 AAAA 的实际出口

表中“核心”表示先到 `TUN_DNS`。“本机”和“远程”指最终收到 DNS 报文的不同模拟解析器。“随默认”在节点默认直连时到本机，改用代理节点时到远程。

| 测试域名的用途 | PassWall | PassWall2 |
| --- | --- | --- |
| 直连名单 `list`、中国名单 `china` | 直接到本机 | 核心 → 随默认 |
| 分流节点域名 `node` | 直接到本机 | 直接到本机 |
| 自定义分流 `Defined_Direct` | 核心 → 本机 | 核心 → 本机 |
| 自定义代理分流 `Proxy` | 核心 → 远程 | 核心 → 远程 |
| 普通域名 `ordinary` | 核心 → 随默认 | 核心 → 随默认 |
| 仅在 PassWall 代理名单的 `other` | 核心 → 随默认 | 核心 → 随默认 |

PassWall2 对照使用相同域名，未导入 PassWall 的名单。即使远程解析器的网络出站为 `direct`，解析器仍是远程。对应配置代码见 [PassWall 入口](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/7b42a315d8cf94790cc2f6cac0db530f2ad6e453/luci-app-passwall/root/usr/share/passwall/helper_dnsmasq.lua#L661-L699) 和 [PassWall2 核心选路](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0/luci-app-passwall2/luasrc/passwall2/util_xray.lua#L1912-L1981)。

## 哪一跳丢失来源

以下每行均可在同一组 336 次查询里对照。以分流节点默认直连、没有固定 ECS 为例。

| 输入 | 实测 |
| --- | --- |
| 客户端无 ECS，入口不加 ECS | 112 次查询的所有下游观测点均无 ECS，本机和远程 UDP 解析器看到的源地址都是 `127.0.0.1`。 |
| 客户端自带测试 ECS，入口不处理 | 绕过核心的 32 次均保留客户端提供的同一个 ECS 值，两台客户端无法区分。 |
| 入口先去掉来包 ECS，再按客户端地址加 /32 | 绕过核心的 32 次均保留正确 ECS。经过核心的 80 次在入口均带有正确 ECS，40 次 A、AAAA 到达最终解析器时全部失去 ECS。 |

默认出站改成代理，来源行为相同。额外一组在默认直连配置传入 `remote_dns_client_ip=198.51.100.203`。PassWall 生成[全局 clientIp](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/7b42a315d8cf94790cc2f6cac0db530f2ad6e453/luci-app-passwall/luasrc/passwall/util_xray.lua#L1769)，经核心的 48 次 A、AAAA 全部带相同的 `198.51.100.0/24`，包括发往本机的请求。PassWall2 的 Xray 配置没有该字段，72 次经核心的 A、AAAA 仍无 ECS。两者都无法靠这个参数区分设备。

## TXT 和 HTTPS 的反例

只考察上表中按客户端重建 ECS 且经过核心的 80 次。其余 40 次如下。

- [PassWall 的 DNS 出站](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/7b42a315d8cf94790cc2f6cac0db530f2ad6e453/luci-app-passwall/luasrc/passwall/util_xray.lua#L1923-L1934) 将 8 次 TXT 和 8 次 HTTPS 查询送往 TCP 改写目标，16 次均保留客户端 /32，包括 `Defined_Direct`。生成器选择的目标地址在实验中绑定到私有回环接口。未向公网发送请求。
- [PassWall2 的 DNS 出站](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0/luci-app-passwall2/luasrc/passwall2/util_xray.lua#L1855-L1876) 将 12 次 TXT 发往本机解析器，均保留客户端 /32，包括代理分流域名。12 次 HTTPS 查询由核心返回空答案，本机和远程解析器均未收到。

因此，若仅改 dnsmasq，应把客户端信息限定在**已确定直达专用本机接收端**的请求上，并在该接收端消费后删除。对将交给核心的请求，任何仅依赖原始 ECS 的方案都无法覆盖所有类型。完整方案需要核心在本机保留独立的来源信息，选定最终解析器后仅向受控接收端传递，另行处理缓存、并发合并和失效退回。参见[入口实验](passwall-ingress-3.9.md)和[AGH 归属验证](passwall-client-ip-3.9.md)。

## 离线复现

需要 Linux x86_64、Python 3、Bash、util-linux 和可用的非特权用户命名空间。先准备[测试运行时](../scripts/prepare-test-runtime.sh)产出的 `rootfs.tar.gz` 与 `apk/sbin/apk.static`。依照 [SHA256SUMS](../scripts/research/routing/SHA256SUMS) 将其余 15 个文件放进同一个资源目录。

- 两个源档分别命名为 [pw.tar.gz](https://codeload.github.com/Openwrt-Passwall/openwrt-passwall/tar.gz/7b42a315d8cf94790cc2f6cac0db530f2ad6e453) 和 [pw2.tar.gz](https://codeload.github.com/Openwrt-Passwall/openwrt-passwall2/tar.gz/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0)。
- Lua、liblua、libubox-lua、libubus-lua 和 libuci-lua 来自 [base](https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/)，LuCI 与 liblucihttp-lua 来自 [luci](https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/luci/)，Xray 来自 [packages](https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/)。滚动软件源中的包可能更新，脚本只接受列表中的摘要。

```sh
bash scripts/research/routing/run.sh /path/to/test-runtime /path/to/assets
```

[脚本](../scripts/research/routing/run.sh)先校验所有输入，随后在一次性目录和独立命名空间中运行。共输出 18 行，每行 56 次。未测试真实运营商、真实代理服务器、流量防火墙、劫持开关切换、额外直连实例、sing-box、ChinaDNS-NG、IPv6 客户端或跨设备并发。没有用这些结果推断生产中的命中比例，也没有改动插件或生产环境。

## 同名查询恢复时序对照

在相同运行时和素材目录下可单独运行[时序探针](../scripts/research/routing/timing.py)。参数、统计口径与观察结果见 [3.8.13 补充验收](maintenance-3.8.md)。此项不发送 ECS，仅对照模拟直连解析器失去响应或快速报错后，不同路径的请求分别何时恢复。它不会令生产服务重启。

```sh
bash scripts/research/routing/run.sh /path/to/test-runtime /path/to/assets --timing
```

每轮 2 个插件 × 3 种状态 × 5 个观察点，输出 30 行。每行的分子为在 350 毫秒内收到成功且含一条回答的请求数，分母为发出的请求数。`first` 为收到首次成功应答相对故障开始的秒数，`upstream` 列出模拟接收端最早六次收到查询的时间，`errors` 只统计已收到的不成功答复。持续时间取决于测试机调度。脚本验证路径与基本可用性，不以某个固定恢复时间作为通过条件。
