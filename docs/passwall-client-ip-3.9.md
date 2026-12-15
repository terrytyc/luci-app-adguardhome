# 3.9 直连查询客户端 IP 透传预研

**优先推进可选的[客户端统计入口](passwall-lan-3.9.md)。** 让 AGH 从 LAN 首跳直接获得设备 IP，在放行后交还原生分流。这个方案已在隔离双栈 LAN 跑通，不用复制域名规则。代价是默认策略下代理域名也会出现在 AGH。已有 3.8 模式继续保留。另见[共享核心及专用直连出口的实测](passwall-core-path-3.9.md)。

下文讨论更严格的需求，即**仅直连的查询进入 AGH 且显示设备 IP**。已在固定直连分支验证从客户端到 AGH 的日志、统计与过滤。两套分流插件的普通查询常常要到核心内才能确定出口。全局打开 ECS 无法覆盖这些路径，还会把地址带到其他接收端。实验均未接入生产网络。

| 想确认的事情 | 证据 |
| --- | --- |
| 换 dnsmasq 版本或关缓存能解决吗 | [两个原版各 20 组对照](passwall-versions-3.9.md)均发现同名并发请求仍会合并 |
| 确认直连后能否保留来源 | [有条件地添加 ECS 并区分来源](passwall-ingress-3.9.md)能防止不同设备共用第一份结果 |
| 是否真的出现在 AGH 查询和统计中 | [固定直连链路 12 组验证](passwall-chain-3.9.md)同时核对过滤、日志、统计、回退和热查询开销 |
| 配置变化时能否保留隐私 | [在途重试](passwall-reload-3.9.md)复现旧信息进入新目标，附带实验修订只覆盖两组 UDP 场景 |
| 能否只改 PassWall 或 PassWall2 的上游 | [原版配置生成器与 Xray](passwall-routing-3.9.md)实测表明，同一域名的不同记录类型也可能走不同路径 |

## 地址在哪里丢失

开启 DNS 劫持时，首先接收客户端查询的通常是独立 dnsmasq。关闭时，共用系统 dnsmasq。它们向上游新建请求后，下游看到的对端可能只剩 `127.0.0.1`。开关劫持只改变入口，无法恢复已经丢失的来源。参见 [PassWall 入口](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/26.12.1-1/luci-app-passwall/root/usr/share/passwall/app.sh#L1351-L1397)和 [PassWall2 入口](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/26.12.1-1/luci-app-passwall2/root/usr/share/passwall2/app.sh#L861-L896)。

AGH 1.0.1 用请求来源生成[日志和统计](https://github.com/AdguardTeam/AdGuardHome/blob/v1.0.1/internal/dnsforward/stats.go#L29-L69)，统计优先使用 [ClientID](https://github.com/AdguardTeam/AdGuardHome/blob/v1.0.1/internal/dnsforward/stats.go#L153-L164)。[dnsmasq 的 add-subnet](https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html) 会向上游发送 EDNS Client Subnet（ECS），还会影响缓存。[AGH 使用的 dnsproxy](https://github.com/AdguardTeam/dnsproxy/blob/v0.86.0/proxy/dnscontext.go#L42-L72) 将 ECS 与客户端地址分开保存。全局打开 ECS 既不能直接解决归属，又可能把内网地址发给其他上游。

## 首跳 dnsmasq 的隔离验证

在仅有回环接口的网络命名空间内运行 OpenWrt 25.12.0 x86/64 自带的 dnsmasq 2.91。用 `server=/direct.test/127.0.0.1#15331` 和 `server=/proxy.test/127.0.0.1#15332` 模拟两路分流。两个本机应答器分别返回固定 A 记录 `198.51.100.20`、`198.51.100.30`，TTL 为 120 秒。客户端甲、乙分别绑定 `192.0.2.11`、`192.0.2.12`，另用 `2001:db8::11`、`2001:db8::12` 重测。每组更换域名，并发组在两次 UDP 查询发出 120 毫秒后才应答。

| 单实例配置 | 同名依次查询甲、甲、乙 | 同名并发查询甲、乙 | 两路上游实际所见 |
| --- | --- | --- | --- |
| 默认缓存 150 条 | 各路 1 次 | 各路 1 次 | 对端均为 `127.0.0.1`，无 ECS |
| 加 `add-subnet=32,128` | 各路 3 次 | 各路 1 次 | 对端仍为回环，直连和代理都收到完整客户端 IP 的 ECS |
| 再设 `cache-size=0` | 各路 3 次 | 各路 1 次 | 仍向两路发送 ECS |

并发时两台设备均收到正确应答，但 ECS 只记录先到者，交换顺序后只记录乙。关闭缓存也无法阻止此次合并。IPv4、IPv6 结果一致。测试覆盖客户端不带 EDNS 或带空 OPT、上游不回传或回传 ECS，未接入真实代理。

**不能用这个单实例的全局 `add-subnet` 安全实现仅直连出口透传。** 域名规则选择上游，未限制 ECS 的发送范围。即使下游再删除代理分支的 ECS，合并后也无法找回第二个客户端。这要求在首跳按来源隔离需要独立策略的查询，且仅在确认选中本机直连出口后传递身份。

## 设计取舍

1. 在首次接收 LAN 查询时取实际来源 IP，让来源随本次请求传到做出直连决定的位置。保留原有分流、地址集合写入和响应返回路径。不能按域名、时间或 DNS 事务号事后猜测设备。
2. 仅在确认选中 AGH 的直连出口，把原查询经本机受信任的 DNS-over-HTTPS（DoH）转发给 AGH。由本机转发端生成 `X-Real-IP`，不沿用来访头，不附加 ClientID。复用连接，限制并发和等待时间，禁止按请求派生进程。只发送一次真实查询，避免补发统计请求。
3. [AGH 支持受信任代理头](https://adguard-dns.io/kb/adguard-home/configuration/)，[dnsproxy 会校验代理来源](https://github.com/AdguardTeam/dnsproxy/blob/v0.86.0/proxy/serverhttps.go#L239-L255)。只允许专用本机转发地址，校验证书。保持[模板](../luci-app-adguardhome/root/usr/share/luci-app-adguardhome/default.yaml)的明文 DoH 关闭，不自动扩大信任范围、关闭匿名化或改变管理监听。需验证按 IP 生效的客户端策略、访问控制和限速。

| 分流路径 | 最小验证范围 |
| --- | --- |
| PassWall 的 dnsmasq 分流 | 先选[明确交给 LOCAL_DNS 的直连列表](https://github.com/Openwrt-Passwall/openwrt-passwall/blob/26.12.1-1/luci-app-passwall/root/usr/share/passwall/helper_dnsmasq.lua#L467-L477)。需要首跳解析器配合，把来源和查询一起交给本机转发端。仅替换上游 IP 和端口无法传递来源。 |
| PassWall2 的核心分流 | [默认请求交给 TUN_DNS](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/26.12.1-1/luci-app-passwall2/root/usr/share/passwall2/helper_dnsmasq.lua#L274-L294)，还可能经过[额外的直连解析实例](https://github.com/Openwrt-Passwall/openwrt-passwall2/blob/26.12.1-1/luci-app-passwall2/root/usr/share/passwall2/app.sh#L102-L125)。需逐跳证明核心能接收并保留来源，且只在直连出口使用。仅测试节点域名不能证明普通直连域名已覆盖。 |

## 本机 DoH 到 AGH 的隔离验证

使用[本机 DoH 实验脚本](../scripts/research/client-ip/README.md)和 OpenWrt 25.12.0 x86_64 的 AGH 1.0.1-r2 复测。启用查询日志和统计，关闭 IP 匿名化、明文 DoH 和 ECS，`dns.trusted_proxies` 仅含 `127.0.0.9/32`。代理和直连的模拟上游都在临时网络的回环接口上。

每轮甲为 `192.0.2.11`，乙分别取 `192.0.2.12` 和 `2001:db8::12`。前四个请求共用同一个 TLS 连接。并发组暂扣乙的首个直连上游答复，要求甲先得到针对自己地址的拦截结果。再交换连接，查三轮缓存。每次核对 DNS 应答、`/control/querylog` 和 `/control/stats`。

| 场景 | 日志和统计 |
| --- | --- |
| 各查一个独有域名，再查同一域名 | 分别归属甲、乙，各 2 次 |
| 甲乙同时查 `policy.test`，连事务号也相同 | 甲 4 次均拦截，乙 4 次放行，其中 3 次命中缓存 |
| 非受信地址带来源头，受信地址不带来源头 | 各记一次连接来源，分别为 `127.0.0.8` 和 `127.0.0.9` |
| 甲乙各查询一次代理域名 | 两次均交给独立应答器，AGH 不计入 |

每轮 AGH 收到 14 次 DoH 请求，两个设备各占 6 次，两个对照地址各 1 次。该单跳实验使用合成分流，说明 AGH 可按单次 DoH 请求归属，不代表现有分流链能提供地址。

## 进入实现前的条件

优先研究 PassWall 明确分配到单一本机直连端的名单。普通 `Defined_Direct` 以及 PassWall2 在核心内分流的查询，须从请求入口保留可信来源，穿过缓存与查询合并层，直至实际选择本机直连解析器。可评估让分流核心在此处直接生成受信任的本机 DoH 请求，减少额外转发进程。做不到时不支持该路径。不要在 AGH 重写第二套分流规则，也不要将来源写入共享代理上游。

## 仅直连透传的最小验收与退出条件

- 在隔离环境用两个客户端各发出带唯一标签的直连、代理和本地域名查询，覆盖两套分流插件、劫持开关、IPv4 和 IPv6、UDP 和 TCP。比对[查询日志的 client](https://github.com/AdguardTeam/AdGuardHome/blob/v1.0.1/openapi/openapi.yaml#L2114-L2125) 和[统计的 top_clients](https://github.com/AdguardTeam/AdGuardHome/blob/v1.0.1/openapi/openapi.yaml#L1774-L1777) 的增量。代理请求不得进入 AGH，外部上游不得收到新增的客户端身份信息。
- 用两台设备并发查询同名域名，配置不同的过滤结果，验证不会串用缓存或合并不同设备的请求。首跳缓存命中时 AGH 收不到查询，统计只覆盖实际送达的请求。若要求逐次计数，须另测直连分支跳过前置缓存的代价。
- 分别停掉转发端、AGH 和分流插件，测试重启、端口变化与恢复。可选透传默认关闭。验证身份链路不可用时回到原直连 DNS 的影响。只有统计需求且接受归属缺失时才允许这样降级。按设备强制过滤需要明确的故障策略。AGH 不可用时核对 3.8 的系统上游回退，禁止新增代理域名向运营商投递的路径。
- 对照原链路记录查询成功率、延迟分位数、并发进程峰值和内存峰值。任一路径出现错误归属、重复查询、分流改变或回退失效，就保留原路径，并在界面说明该组合不支持透传。
