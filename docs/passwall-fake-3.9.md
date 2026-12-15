# 3.9 预研 · AGH 前置与 Xray FakeDNS

**在四种隔离配置中，关闭 AGH 缓存后，前置 AGH 保留了 FakeDNS 地址、1 秒 TTL 和 TCP 域名还原能力。** 只重启分流 Xray 就会丢失旧地址映射。开启 AGH 缓存并把最小 TTL 提高到 60 秒后，四种配置都复现了 DNS 返回旧地址、随后连接失败。

## 观察结果

组合为 PassWall 与 PassWall2，分别使用系统 dnsmasq 的 53 端口或独立实例的 11400 端口。两个插件均由[原有生成流程](../scripts/research/routing/generate.sh)启用分流节点的 `fakedns` 和 `Proxy_fakedns`。客户端始终查询网关的 53 端口。接入时流量经 AGH 回到原 dnsmasq，再交给分流 Xray。dnsmasq 和 Xray 的普通 DNS 缓存均关闭。

| 对照 | 四种组合均观察到的结果 |
| --- | --- |
| 先原生查询，再接入 AGH | 同一 Xray 进程中，`warm.proxy.example.org` 的 A 和 AAAA 地址保持不变。 |
| 首次查询就经过 AGH，再撤回入口 | `cold.proxy.example.org` 的新地址来自同一组假地址池，撤回后保持一致。每组核实 5 条 AGH 查询记录，统计按两个 IPv4 和一个 IPv6 客户端分别计为 2、1、2。 |
| 分流 Xray 重启，AGH 缓存关闭 | 等待 1.1 秒后再次查询 A，返回有效映射并能连回测试端点。 |
| 分流 Xray 重启，AGH 缓存开启且最小 TTL 为 60 秒 | AGH 命中旧记录，实测剩余 58–59 秒，连接失败。撤回 AGH 后重新查询并连接成功。 |

例如，PassWall 系统实例的一次重启对照中，AGH 仍返回 `198.18.187.78`，撤回后重新查询得到 `198.18.197.79`。具体地址随运行变化。A 和 AAAA 分别落在 `198.18.0.0/16` 和 `2001:2::/48`，直连和远程两个模拟 DNS 端点都没有收到这些代理域名的查询。

[验证脚本](../scripts/research/routing/fake.py)让客户端直接连接假地址，只发送不含主机名的 16 字节数据。生成的 Xray 透明入口负责还原域名。第二个 Xray 作为本机 SOCKS 测试节点，只有它配置了合成域名到回环端点的静态映射。每次成功都检查第二个 Xray 日志中的完整目标域名和端口，并核对端点回送的数据。四组共验证 56 次成功连接及 4 次预期的过期映射失败。

## 复现与上线条件

按[分流实验的离线复现说明](passwall-routing-3.9.md#离线复现)准备运行时及资源，运行时目录还需包含 `adguardhome.apk`。使用 Linux x86_64、Python 3.12、BusyBox、支持命名空间的 util-linux，以及支持 veth、双栈 nftables 和连接跟踪分区的内核。

```sh
bash scripts/research/routing/run.sh /path/to/test-runtime /path/to/assets --fake
```

实验仅在私有命名空间内运行，使用 dnsmasq 2.91、Xray 26.11.9-r2 和 AGH 1.0.1。透明转发使用仅覆盖假地址池和测试端口的合成规则。未覆盖生产防火墙、UDP 应用流量、其他代理核心或客户端长期自行缓存。

建议使用 FakeDNS 时让专用 AGH 入口关闭缓存，避免中间层抬高 TTL 或提供过期结果。不能保证这一点时应保留原生分流路径。撤回入口只能改变后续查询的去向，客户端已经缓存的假地址仍可能需要重新解析。
