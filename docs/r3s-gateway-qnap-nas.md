# R3S 做网关、QNAP 回归纯 NAS

> 状态：设计稿（2026-12-18）。与
> [`yunshu-split-container.md`](yunshu-split-container.md)、
> [`sing-box-unified-ingress.md`](sing-box-unified-ingress.md) 是**互斥的
> 备选架构**——那份是"QNAP 继续做网关"，本文是"网关搬回 R3S"。
> 二选一，不要同时实施。

## 1. 结论

**R3S 做网关是这三种方案里最解耦的**，且当前网络条件下没有任何性能代价：

- 家庭宽带 **< 100Mbps**，RK3566 的用户态隧道吞吐是几百 Mbps 量级
  （300~600Mbps 实测区间），**CPU 不是瓶颈**，AES-NI 缺失也无所谓；
- 直连转发（NAT）和 NAS 的 SMB/NFS 流量走 2.5G 交换机 L2 直通，
  R3S 不在数据面里；
- 隧道是唯一在 R3S 上跑的、有 CPU 成本的东西，100Mbps 下占用可以忽略。

QNAP 侧从"网关宿主"回归"纯 NAS"：一个口进 2.5G 交换机，静态 `.2`，
网关与 DNS 都指 `.1`。

## 2. 为什么它比前两份方案更优

前两份方案是在 QNAP 上**模拟**路由器的职责（nspawn 容器 + veth + hairpin
SNAT + conntrack），而 R3S 本来就是路由器：

| 维度 | QNAP 做网关（前两份方案） | R3S 做网关（本文） |
|---|---|---|
| YunShu 网络路径 | nspawn 容器 → veth → br-lan → hairpin SNAT → conntrack | **host netns，tun0 直接在宿主，零 veth**（`yunshu.md` 的 `--network host`） |
| 故障域 | **NAS 重启/升级 = 全屋断网**（`nixos-rebuild` 是最高频操作） | NAS 重启完全不影响网络 |
| 职责 | 一台机器同时是存储 + 网关 + 隧道 + DNS | 各司其职：R3S 常驻低功耗路由器，QNAP 只做存储 |
| 迁移工作量 | 新增 main-router / sing-box / yunshu 三套容器配置 | **纯删除**：R3S 侧已全部建好（`mode/yunshu`、sing-box endpoints、`gen-vpn-domains`、`vpn-routes` 都在仓库里） |
| 数据面跳数 | 6 容器 → 3 容器（前两份方案的终态） | 0 容器（隧道直接在宿主 netns） |
| 带宽上限 | QNAP N5095（有 AES-NI） | RK3566（无 AES-NI）——**100Mbps 下两者都不是瓶颈** |

## 3. 目标拓扑

```text
                      2.5G 交换机（二层汇聚，透明）
                                │
        ┌───────────────────────┼───────────────────────┐
        │                       │                       │
┌───────▼───────┐      ┌────────▼────────┐     ┌────────▼────────┐
│ NanoPi R3S    │      │ QNAP NAS 宿主   │     │ 局域网其余设备   │
│ .1            │      │ .2              │     │ 192.168.10.x     │
│               │      │                 │     │                  │
│ dnsmasq 分流  │      │ 静态 IP / GW .1 │     │ GW/DNS = .1      │
│ 路由 + SNAT   │      │ DNS .1          │     │                  │
│ yunshu tun0   │      │ SMB/NFS 直通 L2 │     │                  │
│ sing-box 隧道 │      │                 │     │                  │
└───────┬───────┘      └─────────────────┘     └──────────────────┘
        │
        │ wan（上游 CPE）
        ▼
     互联网
```

| 角色 | 地址 | 职责 |
|---|---|---|
| R3S | `192.168.10.1` | 默认网关、DHCP、DNS 分流、YunShu 隧道、sing-box 全部入站 |
| QNAP NAS | `192.168.10.2` | 存储服务（SMB/NFS/Syncthing/…），经 L2 交换机直通 |
| 其余设备 | `192.168.10.100~200` | DHCP 租约 |

## 4. QNAP 侧删除清单

### 4.1 模块

| 路径 | 处置 |
|---|---|
| `modules/gateway/` 整组 | **删除**（main-router / tailscale / ts-ecs / wg-spoke / cloudflared / cloudflare-mesh / bridge-iface / default） |
| `modules/services/yunshu-proxy.nix` | **删除**（R3S 侧已有 yunshu 容器，NAS 不再需要第二份登录态） |
| `modules/services/default.nix` | 移除 `./yunshu-proxy.nix` 的 import |
| `configuration.nix` | 移除 `./modules/gateway` 的 import |
| `modules/network/links.nix` | **删除**（MAC 锚定只为容器固定接口名；宿主不再需要 `wan`/`lan` 命名） |
| `modules/network/default.nix` | 接口名改回物理名（`enpXsY`），端口表随之调整 |

### 4.2 flake 输入

```nix
# 删除
yunshu-router = { url = "git+https://github.com/allenmagic/yunshu-nix"; ... };
router-container = {
  url = "git+https://github.com/allenmagic/router-container";
  inputs.yunshu-nix.follows = "yunshu-router";
};
```

`flake.lock` 随之收缩（`nix flake update` 后本地 lock 变小）。

### 4.3 sops 密钥

| 密钥 | 处置 |
|---|---|
| `tailscale-auth-key` / `headscale-ecs-auth-key` | **保留**（R3S 侧要用，但值不在此仓库——若 R3S 的 secrets 独立则可删） |
| `wg-spoke-private-key` / `wg-spoke-preshared-key` | 同上 |
| `cloudflared-token` / `cloudflare-mesh-token` | 同上 |
| `ezbookkeeping-secret-key` 等应用密钥 | **不动** |

> 判断标准：这些密钥的所有消费方（容器）都删了，`restartUnits` 指向的
> 单元不存在了，就删；否则保留。**迁移窗口内先保留**，确认 R3S 侧
> 跑通后再清。

## 5. QNAP 宿主网络简化

### 5.1 物理口

不再需要 `wan`/`lan` 锚定命名——QNAP 只用一个口进 2.5G 交换机：

```nix
# modules/network/default.nix（简化后）
networking.interfaces.enp3s0.ipv4.addresses = [
  { address = "192.168.10.2"; prefixLength = 24; }
];
networking.defaultGateway.address = "192.168.10.1";
environment.etc."resolv.conf".text = "nameserver 192.168.10.1";
```

（接口名以 `iw dev` / `ip -br link` 实测为准；QNAP TS-564 的两个 igc 口
一个是 2.5G、一个是千兆，选 2.5G 那个。）

### 5.2 防火墙

宿主机不再做三层转发，`modules/network/default.nix` 的端口表
（Samba/NFS/Syncthing/WebDAV/Glance/Gitea/Vaultwarden/…）**不变**——
它们监听在 `.2` 上，从 LAN 直连。

### 5.3 DHCP / DNS

全部由 R3S 的 dnsmasq 提供（`nanopi-r3s` 仓库的 `mode/base/dnsmasq.d`）。
QNAP 侧**不需要任何** dnsmasq / DHCP 配置。

> 如果 NAS 的静态 IP 想从 DHCP 拿（按 MAC 绑定），在 R3S 的
> `10-static.conf` 里加一条即可；否则 QNAP 侧静态配置最省事。

## 6. 迁移步骤（可回滚）

1. **R3S 先上线**：按 `nanopi-r3s` 仓库的构建流程烧卡，验证
   `.1` 的 DHCP/DNS/隧道全部正常。此时 QNAP 仍是旧网关——R3S 先作为
   第二台设备接在交换机上，**不抢 `.1`**。
2. **切换默认网关**：QNAP 改成静态 `.2` + `defaultGateway = .1`，
   重启网络。验证 NAS 能出网、SMB/NFS 正常。
3. **逐设备切换**：客户端 DHCP 续租后自动指向 `.1`（R3S）。观察
   24h 无异常。
4. **删除 QNAP 容器**：按 §4 清单删代码，`nixos-rebuild switch`。
5. **回滚**：迁移窗口内保留旧分支（`git branch backup/gateway-on-qnap`），
   回滚 = `git checkout` 旧分支 + rebuild + 重启网络。

## 7. 验收清单

- [ ] R3S `.1` 的 DHCP 正常下发，客户端自动拿到网关/DNS
- [ ] `dig @192.168.10.1 github.com` 返回 `198.18.x.x`（fake-IP 分流）
- [ ] 隧道吞吐 ≥ 100Mbps（宽带跑满无降速；`iperf3` 压测）
- [ ] QNAP 的 SMB/NFS 从客户端访问正常（L2 直通，不经 R3S）
- [ ] QNAP 重启不影响全屋网络（核心验收点）
- [ ] tailnet / headscale / WG / cloudflared 全部在 R3S 侧可达
- [ ] `nixos-rebuild switch` 在 QNAP 上不再断网

## 8. 与前两份文档的关系

| 文档 | 状态 |
|---|---|
| [`yunshu-split-container.md`](yunshu-split-container.md) | **备选架构**（QNAP 继续做网关时的拆分方案），本文实施后不再需要 |
| [`sing-box-unified-ingress.md`](sing-box-unified-ingress.md) | 同上；但其中的 **sing-box 配置**（§4.2 的 endpoints/inbounds 骨架）在 R3S 侧已经存在（`nanopi-r3s` 仓库的 `mode/yunshu/sing-box/config.json`），本文不重复 |
| [`gateway.md`](gateway.md) | 双网关时期的设计记录，历史参考 |
| [`firewall.md`](firewall.md) | XDP 分层细则——**R3S 侧仍适用**（`nanopi-r3s` 的 nftables 规则同源），QNAP 侧不再需要 |

## 9. 风险

1. **单点**：R3S 挂了全屋断网（和任何单网关拓扑一样）。缓解：备用 SD
   卡 + 配置在 git 里，换卡 10 分钟。
2. **R3S 磁盘寿命**：SD 卡是有磨损的。日志/状态写到 tmpfs 或外置
   USB，`yunshu.md` 已有相关约定（`/var/lib/yunshu` 持久化）。
3. **100Mbps 是当前值**：如果未来升级千兆宽带，RK3566 的隧道吞吐
   会成为瓶颈——到时可以重新评估本文 vs `yunshu-split-container.md`。
   但这个判断有明确触发条件，不需要现在预防。
