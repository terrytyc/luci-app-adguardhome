# 3.9 预研 · DNS 缓存对 PassWall 地址集合的影响

**清空分流集合后，客户端可能继续拿到正确的 DNS 答案，内核里却没有对应地址。** [客户端统计入口](passwall-lan-3.9.md)应避免新增 AGH 缓存层。前端 dnsmasq 的缓存和 PassWall2 的部分核心缓存也会影响回填。仅关闭 AGH 缓存不能解决后两种情况。

## 清空集合后重查

下表统计 7 个域名的 A 和 AAAA 查询完成后，在预期集合中实际读到的地址条目数。每个域名使用不同的模拟地址。共享系统端口 53 与独立端口 11400 的结果一致。

| 缓存条件 | PassWall | PassWall2 默认 | PassWall2 启用直连地址写入 |
| --- | ---: | ---: | ---: |
| 原生入口首次查询 | 12 | 2 | 12 |
| AGH 前置，首次放行 | 12 | 2 | 12 |
| 清表后，所有测试缓存关闭 | 12 | 2 | 12 |
| 清表后，仅 AGH 命中缓存 | 0 | 0 | 0 |
| 清表后，仅前端 dnsmasq 命中缓存 | 0 | 0 | 0 |
| 清表后，仅 Xray 开启缓存 | 12 | 2 | 2 |
| 使对应缓存失效，清表后再查 | 12 | 2 | 12 |

[PassWall 的前端](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/7b42a315d8cf94790cc2f6cac0db530f2ad6e453/luci-app-passwall/root/usr/share/passwall/helper_dnsmasq.lua#L661-L757)为节点、直连名单、中国名单、代理名单、自定义分流域名写集合。本次自定义直连和代理两个域名均写入 `psw_shunt` 及其 IPv6 集合。普通域名没有集合。Xray 命中缓存时，前端仍会收到新的上游答复，可以按域名写入地址。

[PassWall2 的前端](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0/luci-app-passwall2/root/usr/share/passwall2/helper_dnsmasq.lua#L284-L320)只给节点域名写 `psw2_vps` 和 `psw2_vps6`。开启 [write_ipset_direct](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/f1d6aab0065cb8787d35b3a4aa3e428cea0a99a0/luci-app-passwall2/root/usr/share/passwall2/app.sh#L108-L129) 后，核心选中直连解析器时会经过额外实例。Xray 命中缓存会跳过该实例，本次有 10 个白名单地址未回填。

## 阻断与切换

- 设备乙放行并重复查询后，设备甲请求相同名称，AGH 对甲全部阻断，没有上游请求。已有集合成员仍在。清表后甲再次请求，集合保持为空。因此，按设备过滤 DNS 不会撤回另一台设备先前写入的全局地址。
- 在各自独立的缓存组中，实验分别清除 AGH 缓存、向前端 dnsmasq 发送 SIGHUP、重启测试 Xray，再清表并重查，均恢复预期条目。操作只发生在临时环境。生产切换宜先保留原生分流集合。若软件重建集合，应同时验证对应缓存和重新查询后的内核成员。
- 每组另有两个源地址例外查询，分别用 TCP 和 UDP。它们均按模拟 ACL 绕过 AGH，未计入其统计。共享端口仍经过分流前端，独立布局的例外设备走普通系统解析器。

## 验证与复现

[测试脚本](../scripts/research/routing/sets.py)沿用真实 Lua 生成器、AGH 1.0.1、Xray 26.11.9-r2 和隔离 LAN。使用 dnsmasq-full 2.93-r4 保留生成的 `nftset` 指令。[集合准备脚本](../scripts/research/routing/sets.sh)提取两套 26.12.1-r1 源码的 `gen_nftset` 函数，用固定参数调用 PassWall2 的 `run_ipset_dnsmasq` 生成额外实例配置。在内核实际建表，逐阶段读取 `nft -j`，核对集合名称和地址。

三种分流配置 × 两种入口 × 四种缓存条件，共 24 组，每组 100 次查询。每组包含原生入口 14 次、经 AGH 的 84 次和例外设备 2 次。AGH 中三台测试设备各有 28 条记录，其中一台全部被阻断。合计 **2400 次查询，全部断言通过**。脚本输出中每阶段括号里的两个数字依次表示集合中可见的地址条目数、最终模拟解析器收到的查询数。

按[离线资源说明](passwall-routing-3.9.md#离线复现)准备运行时和资源目录。运行时还需包含 `adguardhome.apk`。从 [OpenWrt 25.12.0 x86_64 base](https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/) 取得下列五个 APK，按原文件名放入同一资源目录。各包的 SHA-256 见[独立校验清单](../scripts/research/routing/SHA256SUMS.sets)。

- [dnsmasq-full 2.93-r4](https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/dnsmasq-full-2.93-r4.apk)
- [libgmp10 6.3.0-r2](https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/libgmp10-6.3.0-r2.apk)
- [libnetfilter-conntrack3 1.1.0-r1](https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/libnetfilter-conntrack3-1.1.0-r1.apk)
- [libnettle8 3.10.2-r1](https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/libnettle8-3.10.2-r1.apk)
- [libnfnetlink0 1.0.2-r1](https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/libnfnetlink0-1.0.2-r1.apk)

```sh
bash scripts/research/routing/run.sh /path/to/test-runtime /path/to/assets --sets
```

需要 Linux x86_64、Python 3.12 或更新版本，以及支持用户和网络命名空间、veth、nftables 的内核。测试只在临时根替换 dnsmasq 可执行文件，不安装宿主机软件。检查范围包括 DNS 答案、日志、统计与内核集合。未运行完整 PassWall 防火墙生命周期，未测试实际代理业务流量、ChinaDNS-NG、FakeIP 或复杂 ACL。
