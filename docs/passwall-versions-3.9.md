# 3.9 研究 · dnsmasq 2.91 与 2.93 的来源隔离

**升级到原版 2.93 仍不能仅靠配置将真实客户端地址交给直连端。** 两版均会合并不同来源的同名在途 UDP 查询。全局添加 EDNS Client Subnet（ECS）会让代理端也收到地址，单独启用 `add-subnet` 还会保留客户端自带的 ECS。不要把来包 ECS 当作客户端身份。

## 隔离对照

两版均复跑了[首跳实验](passwall-ingress-3.9.md)的原版部分。全局删除并重建 ECS 时，三个地址共四次同名 UDP A 查询在直连、代理两路各合并为一次。IPv6 来源分别经 TCP 查询两路，两端都收到该来源的完整 IPv6 地址。混合上游组同时发送时，两端也都收到 ECS。

增加两台客户端甲、乙，地址为 `192.0.2.11`、`192.0.2.12`，查询编号分别为 701、702。先扣住上游回复，等两台设备查完相同的名字，再按收到的 ECS 返回不同的合成 A 记录。应答后乙再查一次。两版每版各 20 组对照，直连与代理结果相同。

| 选项 | 无来包 ECS，首次上游所见 → 乙重查 | 来包分别带 `.99` 和 `.98`，首次上游所见 → 乙重查 |
| --- | --- | --- |
| 默认 | 无 → 命中缓存 | .99 → .98 |
| `add-subnet=32,128` | 甲 → 乙 | .99 → .98 |
| `strip-subnet` | 无 → 命中缓存 | 无 → 命中缓存 |
| 删除并重建 ECS | 甲 → 乙 | 甲 → 乙 |
| 删除并重建 ECS，`cache-size=0` | 甲 → 乙 | 甲 → 乙 |

所有并发组都只向上游发送一次，甲、乙都收到第一次查询的结果。在依据地址返回不同答案的场景下，乙此时拿到了甲的答案。关闭缓存仍能复现。表中 `.99`、`.98` 表示同一文档网段内与真实来源无关的两个地址。

在 [2.93 源码](https://thekelleys.org.uk/dnsmasq/dnsmasq-2.93.tar.xz)中，`src/edns0.c` 第 415–445 行按全局选项处理 ECS，符合[上游手册](https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html)。`src/forward.c` 第 1948–1952 行设置 `FREC_NO_CACHE`，第 195–207、3227–3248 行查找在途请求时比较标志位、域名等条件，未按来源区分。两次都设置相同标志时，仍可复用首份报文。

因此，若要让 AGH 按设备统计并应用不同策略，首跳仍需同时解决接收方限制和在途请求隔离。只有能确认最终去向为专用本机直连端时才重建来源。代理、混合和不确定路径不能携带该身份。实际发送、重试及切换上游时都需要验证这一点。

## 复现

准备官方 [2.91](https://thekelleys.org.uk/dnsmasq/dnsmasq-2.91.tar.xz) 和 [2.93](https://thekelleys.org.uk/dnsmasq/dnsmasq-2.93.tar.xz) 源码包。脚本按 OpenWrt [v25.12.0](https://github.com/openwrt/openwrt/blob/v25.12.0/package/network/services/dnsmasq/Makefile#L10-L19) 和 [v25.12.5](https://github.com/openwrt/openwrt/blob/v25.12.5/package/network/services/dnsmasq/Makefile#L10-L19) 的 SHA-256 先校验，校验不符即退出。需要 Linux、支持用户及网络和 PID 命名空间的 `unshare`、BusyBox 的 `ip`、GNU 构建工具、`xz` 和 Python 3。

```sh
sh scripts/research/versions/run.sh /path/to/dnsmasq-2.91.tar.xz /path/to/dnsmasq-2.93.tar.xz
```

实验在独立网络命名空间内仅使用回环、文档地址和 `.test` 域名。两版使用上游默认构建选项，未应用发行版补丁。直连与代理均为本机模拟应答器，未连接实际路由器、PassWall 或 AGH，未验证生产固件的行为。
