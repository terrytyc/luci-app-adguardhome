# 直连 DNS 来源归属离线实验

验证真实 AdGuard Home 在复用 DoH 连接、并发同名查询和缓存命中时，能否按客户端分别过滤、写查询日志并统计。首跳是 Python 合成分流器，只把固定的 `proxy.test` 测试报文交给另一个本地应答器。这里没有启动 PassWall、PassWall2 或 dnsmasq，也没有模拟代理隧道。

## 运行

在可创建网络、挂载和 PID 命名空间的 Linux x86_64 测试机以 root 运行。需 Python 3.10+、OpenSSL、BusyBox（带 ip）、util-linux 和 GNU coreutils。使用已备好的 [OpenWrt 测试运行时](../../prepare-test-runtime.sh)，指向含 `usr/bin/AdGuardHome` 和 `lib` 的目录。验证版本为 OpenWrt 25.12.0 x86_64 的 adguardhome 1.0.1-r2。

```sh
TARGET_ROOT=/path/to/prepared-runtime/root sh scripts/research/client-ip/run.sh
```

脚本只复制核心和两个动态库。新命名空间内仅启用回环接口，在临时 chroot 中使用合成配置、独立证书和空数据目录。关闭外部更新、明文 DoH、ECS 和客户端匿名化。HTTPS 证书与地址均须验证。两个 DNS 应答器仅绑定回环地址，测试结束清理临时目录。无法隔离时直接退出。测试配置关闭了管理页认证，**仅供此脚本使用**。

## 每轮断言

分别测试 `192.0.2.11` 与 `192.0.2.12`、`192.0.2.11` 与 `2001:db8::12`，以下称甲、乙。

1. 从 UDP 对端取地址，仅在直连 DoH 请求中写入 `X-Real-IP`。两台设备复用同一 TLS 连接，各查独有域名与 `shared.test`。AGH 仅信任 `127.0.0.9/32`。不受信任地址带头、受信任地址不带头两次对照都须记为连接来源。
2. 先让乙的 `policy.test` 查询到达模拟上游，暂缓应答。甲同时查询同名 A 记录，连 DNS 事务号也相同。甲应按客户端规则先得到 `0.0.0.0`，再让乙得到 `198.51.100.105`。交换 TLS 连接再查三轮，乙命中缓存三次，甲共拦截四次。
3. 在上述请求等待期间，两台设备各查一次 `proxy.test`。模拟代理应答器只应看到回环对端和原封不动的无扩展 DNS 报文。AGH 日志和统计均不得包含这两次查询。
4. 每轮检查 `/control/querylog` 和 `/control/stats`，共 14 条 DoH 记录，甲、乙各 6 条，两个对照地址各 1 条。额外上游报文、错误归属、串用策略或漏计均使脚本失败。

以上默认测试只覆盖合成 UDP 请求和本地 HTTPS 后端。传入 `--chain` 和已下载的原版 dnsmasq 2.91 归档可运行[串联实验](../../../docs/passwall-chain-3.9.md)，另测 UDP、TCP、首跳合并、回退和开销。真实分流和受信任本机进程的身份限制仍需单独验证。脚本不进入安装包。
