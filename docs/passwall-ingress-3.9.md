# 3.9 研究 · 仅向指定直连解析端传递来源

在 dnsmasq 2.91 的隔离实验中，**首跳选定唯一、专用的本机直连解析端后，可以按源 IP 分开请求**。三个来源的四次并发查询产生三份独立的直连请求，代理侧仍能合并和使用缓存。这项实验未改动路由器或安装包。本节验证到本机接收端，另见[与真实 AGH 的串联实验](passwall-chain-3.9.md)和[上游切换时的重试](passwall-reload-3.9.md)。

## 哪一步知道最终去向

核对两套插件 26.12.1-1 的配置生成代码。下表中的直连特指使用受控的本机直连 DNS，不能从规则名称或网络出站标签推断。

| 路径 | 首跳 dnsmasq 能确定的范围 |
| --- | --- |
| PassWall 使用 dnsmasq 分流 | [直连名单与代理名单](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/7b42a315d8cf94790cc2f6cac0db530f2ad6e453/luci-app-passwall/root/usr/share/passwall/helper_dnsmasq.lua#L467-L520) 分别选 `LOCAL_DNS` 和 `TUN_DNS`。[中国列表](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/7b42a315d8cf94790cc2f6cac0db530f2ad6e453/luci-app-passwall/root/usr/share/passwall/helper_dnsmasq.lua#L615-L626) 取决于所选模式。只有生效的目标确实是专用接收端时才满足条件。 |
| PassWall 自定义分流 | [生成 shunt_rules](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/7b42a315d8cf94790cc2f6cac0db530f2ad6e453/luci-app-passwall/root/usr/share/passwall/helper_dnsmasq.lua#L660-L699) 时，即便节点选了 `_direct`，这一段仍把域名交给 `TUN_DNS`。不能靠 `Defined_Direct` 的名字添加身份。[ChinaDNS-NG 分支](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/7b42a315d8cf94790cc2f6cac0db530f2ad6e453/luci-app-passwall/root/usr/share/passwall/helper_dnsmasq.lua#L360-L382) 也把最终决策留到了后面。 |
| PassWall2 普通请求 | [默认目标是 TUN_DNS，节点域名单独走 LOCAL_DNS](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0/luci-app-passwall2/root/usr/share/passwall2/helper_dnsmasq.lua#L274-L298)。[劫持开关](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0/luci-app-passwall2/root/usr/share/passwall2/app.sh#L861-L894) 决定改系统实例还是另起实例，两条路径都可能把普通请求送给同一个核心端口。 |
| PassWall2 核心内部分流 | [Xray](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0/luci-app-passwall2/luasrc/passwall2/util_xray.lua#L1938-L1982) 可让远程解析器经直连出站，仍使用 `_remote_dns`。[sing-box](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0/luci-app-passwall2/luasrc/passwall2/util_sing-box.lua#L2199-L2264) 的 `remote_dns_client_ip` 来自配置。核心需要在选定解析器后再决定是否传递来源，还要处理[额外的直连解析实例](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0/luci-app-passwall2/root/usr/share/passwall2/app.sh#L102-L125)。 |

## 为什么需要改两处

以下行号对应 [dnsmasq 2.91 原版源码](https://thekelleys.org.uk/dnsmasq/dnsmasq-2.91.tar.xz)。实验用[上游文档](https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html)中的 `strip-subnet` 和 `add-subnet=32,128` 重建 EDNS Client Subnet（ECS）。请勿在生产环境全局启用这组参数。

1. **限制接收方。** `forward.c` 第 1932、2480 行在 UDP 和 TCP 查询进入缓存前调用 `add_edns0_config`，实际选路在第 348、2578 行。实验补丁在 `edns0.c` 的 `add_source_addr` 中提前调用原有的 `lookup_domain`，仅对唯一目标 `127.0.0.1#15331` 重建 ECS。其余目标和混合组都删除来包中的 ECS。回环上的其他端口和其他地址上的同一端口均不匹配。没有复制分流名单。
2. **限制合并。** `forward.c` 第 1936 行会给按客户端生成的请求设置 `FREC_NO_CACHE`。第 187 行注释假设这个标志不会传入，但第 195 至 197 行和第 3214 行实际比较的是两边标志是否相等。两边都置位时仍可能合并，第 207 行恢复第一份报文。第 409 行保存的来源只留在本机转发表，第 539 行附近向上游另发报文。实验在 `lookup_frec` 的此类 UDP 请求匹配中增加源 IP 比较，IPv6 还比较作用域。源端口变化仍可复用同一设备的在途查询。回复和内部 DNSSEC 查找不传入这个额外条件。

## 隔离测量

在 Linux x86_64 独立网络命名空间内以相同参数编译、运行原版和[实验补丁](../scripts/research/ingress/selective.patch)。仅使用回环接口、文档地址和 `.test` 域名。默认缓存 150 条，测试将每组并发上限调到 4。四次 UDP A 查询按甲、乙、甲的另一个端口、IPv6 丙的顺序到达。上游暂扣所有回复，随后逆序返回按来源区分的 A 记录。无 EDNS 以及带有无关 ECS 的两轮结果一致。

| 观察点 | 原版全局 ECS | 实验版 |
| --- | --- | --- |
| 直连并发四次 | 1 次上游查询，四个应答都取甲的结果 | 3 次上游查询，四个应答各归其主 |
| 代理并发四次 | 1 次，附甲的 ECS | 1 次，无 ECS |
| 乙随后再次查询同名直连、代理 | 各再发 1 次 | 直连再发 1 次，代理命中缓存 |
| 直连与代理同一上游组，开启并发发送 | 两个接收端都收到 ECS | 两端均无 ECS |
| 另一地址的同一端口 | 带 ECS | 无 ECS |
| IPv6 来源经 TCP 分别查询直连、代理 | 两端均收到 IPv6 ECS | 仅直连端收到 IPv6 ECS |
| 5 个不同来源同时查同一条直连记录，上限 4 | 1 次上游查询，5 个应答都取首个来源的结果 | 4 次独立查询，第 5 个收到 REFUSED，释放槽位后重试成功 |

GNU `size` 测得代码及只读数据段从 392711 增至 393111 字节，增加 400 字节，`data` 和 `bss` 不变。实验未增加守护进程。这个数字不代表运行内存峰值。代价包括一次额外选路查找、直连缓存不复用以及并发时更多在途记录。第五个请求被拒绝是人为压低并发上限的结果。原版 `src/config.h` 的 `FTABSIZ` 默认值为 150。补测将两组域名都指向 15331，每组上限 4 时能同时挂起并完成 8 个查询。不能把单组上限当成全局上限，接收端需要独立的总并发和等待队列限制。

## 复现与上线边界

准备 Linux、支持用户和网络命名空间的 `unshare`、BusyBox 的 `ip`、GNU 构建工具、`patch`、`xz` 和 Python 3。脚本核对 [OpenWrt v25.12.0 记录的 SHA-256](https://github.com/openwrt/openwrt/blob/v25.12.0/package/network/services/dnsmasq/Makefile#L10-L19)，在临时目录编译，退出后清理。没有下载或安装步骤。

```sh
sh scripts/research/ingress/run.sh /path/to/dnsmasq-2.91.tar.xz
```

- 实验固定了接收端和静态服务器组，只验证普通 A 查询。单独的重试实验已复现切换时原补丁会把旧身份带给新上游。自动回退、UDP 截断转 TCP、DNSSEC、其他记录类型、无空间添加选项的报文和不同发行版补丁尚未覆盖。上线前应在实际发送时再次确认接收端，切换上游时不能把带身份的旧报文重发给新目标。
- ECS 是客户端子网提示。专用接收端还需验证发送者，移除携带身份的选项，再用受保护的通道将来源交给 AGH。后续串联实验验证了固定测试报文下 AGH 的查询日志、统计和模拟外部上游。
- 只修改 dnsmasq 无法覆盖共享 `TUN_DNS` 入口。应由核心保留每个请求的来源，按实际选中的解析器决定是否使用。无法证明去向或来源时保留现有 DNS 流程。按源 IP 合并仍会减少同一设备的重复计数，无法承诺每个报文都有独立日志。
