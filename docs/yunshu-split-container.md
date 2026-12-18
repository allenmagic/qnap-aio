# YunShu 拆分容器方案：main-router 只做 DNS 分流 + 路由

> 状态：设计稿（2026-12-18）。未实施，实施顺序与验证清单见 §7。
>
> 目标：把 YunShu 从 main-router 容器里拆出去，**main-router 只保留
> dnsmasq 域名分流 + 静态路由 + Hairpin SNAT**，隧道与 fake-IP DNS 全部
> 落在独立的 yunshu 容器（复用现成的 `yunshu-proxy`，`192.168.10.10`）。
> 该拓扑在 NanoPi R3S 上已经跑通，见
> `nanopi-r3s/nanopi-r3s-rootfs/docs/nanopi_r3s_nixos_vpn.md`。

## 1. 结论

**可行**。R3S 的拓扑就是「物理路由（dnsmasq 域名分流 + nftables SNAT +
静态路由）＋ 一个 `.10` 的 VPN 容器（tun0 + fake-IP DNS）」，QNAP 上只是
把「R3S 物理路由」换成「main-router 容器」——两者都在 `br-lan` 上，
L2 可达，转发语义完全一致。

但**不是**「dnsmasq 把域名指向 yunshu 的 DNS `10.251.1.1`」：`10.251.1.1`
绑在 yunshu 容器内 tun0 上，跨 netns 不可直连（见 §2）。正确的指向对象是
yunshu 容器的 **LAN 地址 `192.168.10.10:53`**。

## 2. 关键纠错：`10.251.1.1` 不能跨 netns 直连

`yunshu-nix/modules/dns.nix` 的注释写明：daemon 把 DNS 绑在 **tun0 地址
`10.251.1.1:53`**，不是 loopback，也不是 eth0。main-router 是另一个 netns，
路由不到这个地址。

正确链路（R3S 文档 §2.1 已定论）：

```text
main-router 内 dnsmasq
  └─ server=/<domain>/192.168.10.10#53        ← 指向 yunshu 容器的 LAN 地址
       └─ yunshu 容器内 nftables prerouting
            iifname eth0 dport 53 dnat to 10.251.1.1:53   ← transparentRedirect
                 └─ 回包经 conntrack 反查，源地址仍是 192.168.10.10:53
```

`services.yunshu.dns.transparentRedirect = true` 由 yunshu-nix 的
`modules/dns.nix:43-52` 提供，`yunshu-proxy.nix` 现在**没开**这一项
（它自己的 dnsmasq 和 tun0 同 netns，直接 `server = [ "10.251.1.1" ]` 就通）。
拆分后 main-router 从外面发查询进 `.10:53`，需要把 `.10` 容器的
`transparentRedirect` 打开。

> ⚠️ 不要试图把 `services.yunshu.dns.listen` 改成 `0.0.0.0` 或 `127.0.0.1`：
> 前者不在选项枚举语义内（地址会被 daemon 绑到不存在的口上），后者会让
> prerouting 的 `dnat to 127.0.0.1` 需要 `route_localnet` 且通常不生效——
> 整条链路会断。保持默认 `10.251.1.1`。

## 3. 目标拓扑

```text
           客户端 / NAS 宿主（.2，在 br-lan 上）
                       │  GW/DNS = 192.168.10.1
                       ▼
        ┌──────────────────────────────┐
        │ main-router 容器  .1         │
        │  dnsmasq：清单内域名 → .10:53 │
        │           其余 → 公网 DNS     │
        │  ip route 198.18.0.0/15       │
        │        via 192.168.10.10     │
        │  nft hairpin SNAT → .1        │
        └──────────────┬───────────────┘
                       │ br-lan（L2）
                       ▼
        ┌──────────────────────────────┐
        │ yunshu 容器  .10             │
        │  tun0 / fake-IP DNS           │
        │  dnsmasq 监听 .10:53          │
        │  transparentRedirect → tun0    │
        │  eth0 ↔ tun0 转发（已就位）    │
        └──────────────────────────────┘
```

| 角色 | 地址 | 职责 |
|---|---|---|
| main-router | `192.168.10.1` | DHCP、客户端 DNS 入口、域名分流、路由、Hairpin SNAT |
| yunshu 容器（复用 `yunshu-proxy`） | `192.168.10.10` | 隧道、fake-IP DNS、`eth0↔tun0` 转发 |

## 4. main-router 侧需要补的三样

### 4.1 静态路由：fake-IP 网段指向 yunshu 容器

```bash
ip route replace 198.18.0.0/15 via 192.168.10.10 dev lan
```

- 网段以 `router-container` 契约里配置的 `fakeIpCidrs` 为准
  （现在是 `198.18.0.0/15`，fake-IP 实际落 `198.19.x` 也在这个段内）。
- 用 `route replace`（幂等），systemd oneshot 或循环守护都可以，
  参考 `router-container/modules/guest/transit.nix` 的写法。

### 4.2 Hairpin SNAT：同网段回包必须对称

```nft
table inet nat {
    chain postrouting {
        iifname "lan" oifname "lan" \
            ip daddr 198.18.0.0/15 ip saddr != 192.168.10.10 \
            snat ip to 192.168.10.1
    }
}
```

不写这条，yunshu 容器的回包会从同网段直接回给客户端、**绕开 main-router**，
非对称路由丢包（R3S 文档 §3.2 的原因分析）。

已有基础（`router-container/modules/guest/nat.nix` 与 `container.nix`）：

| 项 | 状态 |
|---|---|
| `send_redirects = 0`（all/default） | ✅ 已配 |
| `rp_filter = 0`、`checkReversePath = "loose"` | ✅ 已配 |
| forward 链 `iifname lan accept` | ✅ 已配（`container.nix:151`） |
| hairpin SNAT | ❌ 需补（本节） |

### 4.3 dnsmasq：域名清单分流

```conf
# 默认上游改回公网（隧道 DNS 不再出现在 main-router 里）
server = 223.5.5.5
server = 119.29.29.29

# 清单内域名走 yunshu 容器的 fake-IP DNS
server=/google.com/192.168.10.10#53
server=/googleapis.com/192.168.10.10#53
# ... 约 360 条（去重后）
```

- 清单来源：YunShu 控制面下发的 `redirect_nets.pa_apps.domains`，
  快照见 `nanopi-r3s/yunshu-nix/docs/分流域名清单.txt`（6 组、去重 360 条）。
- 生成脚本直接用 `nanopi-r3s/nanopi-r3s-rootfs/scripts/gen-vpn-domains.sh`：
  它处理了 `*..x` / `*.x` / 裸域名三种写法归一化（dnsmasq 的 `/x/`
  已覆盖 apex + 所有子域），并生成全局 `filter-AAAA`（清单内域名不能
  跟 v6 走真 IP 绕过分流）。
- 清单格式漂移时脚本告警；无点关键词（如 `a16z`）dnsmasq 无法表达
  （子串语义），会被丢弃并告警。

### 4.4 MSS clamp（验证项，可能需补）

`router-container/modules/container.nix:148-151` 的 clamp 是
`set rt mtu`——main-router 上到 `198.18.0.0/15` 的路由出接口是 `lan`
（MTU 1500），**实际不 clamp**。隧道 MTU 更小（~1400），大包会撞
PMTUD 黑洞。两个修法二选一：

- 路由上加 `mtu 1400`：`ip route replace 198.18.0.0/15 via 192.168.10.10 dev lan mtu 1400`，
  这样 `set rt mtu` 生效；
- 或在 yunshu 容器的 forward 链里双向 `tcp option maxseg size set 1400`。

## 5. yunshu 容器侧（复用 `yunshu-proxy`）

`modules/services/yunshu-proxy.nix` 已经是独立容器，拆分后可原样复用：

| 项 | 现状 | 拆分后是否要动 |
|---|---|---|
| 固定 IP `192.168.10.10/24`、MAC `02:00:00:10:0a:01` | ✅ | 不动 |
| 登录态 `/var/lib/yunshu-proxy`（设备名 `qnap-yunshu-proxy`） | ✅ | 不动 |
| `ip_forward = 1`、`rp_filter = 0/2` | ✅ | 不动 |
| `l3-fakeip-forward` 链（`eth0↔tun0` 双向 accept） | ✅ | 不动 |
| 容器内 dnsmasq 监听 `.10:53` | ✅ | 不动（main-router 从外面查它） |
| `transparentRedirect` | ❌ 未开 | **打开**（`services.yunshu.dns.enable = true; transparentRedirect = true;`） |
| eth0 masquerade | 刻意不加 | 保持不加（注释：会改掉 tun0 回包的 fake-IP 源地址） |

> 新开容器还是复用 `.10`？**先复用**：登录态现成、SSO 不用重做、
> 控制台不会多设备。若将来想把「NAS 网关出口」与「R3S 代理出口」的
> 带宽/租约隔离，再拆成两个 yunshu 容器（第二个要重新 SSO 登录一次）。

### 5.1 可选优化：给容器补一个 WAN 出口（macvlan）

`.10` 的 LAN 身份**不变**——它仍是 main-router 的 LAN 机器（fake-IP 路由
`via 192.168.10.10 dev lan`、hairpin SNAT、`.10:53` 查询全部照旧）。这里
只是再给容器**加一个网口**，让隧道加密包直出上游：

```nix
containers.yunshu-proxy = {
  # ... 现有配置 ...
  macvlans = [ "wan:wan" ];   # 额外的 WAN 口（LAN 侧仍是 hostBridge br-lan）
};
```

| 接口 | 来源 | 用途 |
|---|---|---|
| `eth0` | nspawn veth → `br-lan` | 内网可达；fake-IP 入站走这条 |
| `wan` | macvlan on 物理口 `wan` | 隧道加密包直出，**不经 main-router 转发** |

**这是可用性优化，不是性能优化**（`tailscale.nix` 头注释是同一个理由）：

- 网关挂掉时隧道仍存活，从外面还能进内网修机器；
- 数据面省下的只是"加密包出口那一段"的 veth 穿越（µs 级，被 tun 用户态
  读写 + 加解密淹没）；
- 代价：多一个固定 MAC（`02:00:00:02:00:XX` 那套）和上游一个 DHCP 租约。

不加 macvlan 完全能跑，加与不加都不影响 §4 的三条 main-router 规则——
**"main-router 做 DNS 分流 + 路由 + SNAT"的结论与 macvlan 无关**。

### 5.2 网关模式下实际是三条腿（别理解成"数据面全绕开"）

客户端 DNS 指向 `.1`、fake-IP 分流场景下，一次请求要走三条腿：

| 腿 | 路径 | 过不过 main-router | macvlan 前后 |
|---|---|---|---|
| ① 入站 fake-IP | client → `.1`（hairpin **SNAT** src→`.1`）→ `.10` → tun0 | **必过** | 不变 |
| ② 加密出口 | `.10` → tun0 加密 → 上游 YunShu 服务器 | 加 macvlan **前**过（default via `.1`）；**后**直出 `wan` | **只有这一段解耦** |
| ③ 解密回包 | `.10`（dst=`.1`）→ `.1`（conntrack **反 SNAT**）→ client | **必过** | 不变 |

准确说法是：**加 macvlan 后，只有②（加密出口）直接 `.10 → wan`；
① 和 ③ 仍然走 main-router**——main-router 是客户端的网关，client 侧的
流量绕不开它。

`yunshu-proxy.nix` 当前**没有** macvlan，默认路由是
`defaultGateway = .1`，所以现在加密包也是 `.10 → eth0 → .1 → wan`。
要变成"直出"，照抄 `tailscale.nix`：

```nix
containers.yunshu-proxy = {
  macvlans = [ "wan:wan" ];
  config = {
    networking.interfaces.wan.useDHCP = true;
    # 删掉 networking.defaultGateway —— 默认路由由 wan 的 DHCP 提供
  };
};
```

**"解耦"解在哪**：

- **不是**：client 流量绕开 main-router（网关模式下绕不开，①③ 都在上面）；
- **是**：main-router 维护/重启时，YunShu 的**加密出口 + 控制面
  （登录/心跳）保持存活**，不用重登；tailnet/WG 的远程入站也仍然可达。

**§4.3 的 hairpin SNAT 规则仍然要写**：它是给①入站腿的（client → `.1`
→ `.10` 时把 src 改成 `.1`，强制 ③ 回包对称返回），跟②走哪条路**无关**。
加不加 macvlan 都得写。

> 若走的是 `yunshu-proxy` 的 **3proxy 模式**（R3S 连 `.10:7890`），
> client→`.10` 本来就是同网段 L2 直连、不过 main-router——那个模式下
> main-router 根本不在数据面里，上面的"三条腿"不适用。

## 6. 配置落点

不动 `yunshu-nix` 的容器/模式部分（CLAUDE.md 的纪律）。`router-container`
的 `vpn` 契约（`modules/contract.nix:13-51`）就是"往容器里塞任意模块"
的口子，`main-router.nix` 里把：

```nix
# 现在：YunShu 全家桶在 main-router 里
vpn = inputs.router-container.vpns.yunshu;
```

换成自己的描述符：

```nix
# 拆分后：main-router 不认识 YunShu，只做 DNS 分流 + 路由 + SNAT
vpn = {
  transit = {
    interface = null;          # 无隧道
    fakeIpCidrs = [ ];         # 契约断言要求与 interface 同时留空
    dnsUpstream = null;        # 默认上游回落到 fallbackDnsServers
  };
  guestModules = [
    ({ ... }: {
      # 4.1 静态路由（route replace 幂等）
      # 4.2 hairpin SNAT（family ip 的 postrouting 链）
      # 4.3 services.dnsmasq.settings.server = [ "/<domain>/192.168.10.10#53" ... ]
      #     + filter-AAAA
      # 4.4 视验证结果补 MSS
    })
  ];
};
```

`services.dnsmasq.settings` 是 attrs 合并的——`guest/dns.nix` 里
`server = upstreams` 与这里追加的 `server = [ ... ]` 会自动合并成同一个
列表，不需要改 `router-container`。

清单文件建议放 `modules/services/` 或 `docs/` 旁的独立 `.txt`，
用 Nix 在求值时读入生成 `server=` 行（保持声明式，不引入运行时脚本）。
若嫌求值读文件的写法丑，给 `router-container` 加个
`router.extraDnsServers` 选项也可以，但那是另一个仓库的改动，先不必要。

## 7. 为什么做（收益）与风险

### 收益

1. **故障域解耦**：main-router 升级/重启不断隧道；隧道重连不断 DHCP/DNS。
   现在是"跑 YunShu 的容器是升级/重启最频繁的"（`docs/gateway.md` §6.6
   的原话）。
2. **DNS 回退语义变好**：现在 `strict-order` 全量走隧道 DNS，隧道断则
   所有解析变慢/失败；拆分后**只有清单内域名**依赖隧道，其余域名走公网
   直连，与隧道状态无关。
3. **main-router 回到"路由器"本职**：一个 dnsmasq + 路由 + SNAT，
   排障面小得多。

### 风险 / 行为变化

1. **清单内域名在隧道断开时直接解析失败**，而不是回落真实 IP。
   这是"域名分流"的固有语义（R3S 文档已接受），故障表现与现在不同。
2. **清单维护**：400 条域名是控制面下发列表的快照（2026-09-15），
   控制面更新后要重新跑 `gen-vpn-domains.sh` 并重新部署。
3. **DNS 依赖 `.10` 容器启动**：main-router 的 dnsmasq 在 `.10` 未就绪时
   对清单内域名超时（`server=` 不自动兜底）。清单内域名在维护窗口内
   短暂不可解析——可接受，但要知道。

### 备选方案 B（未采用）：全量 DNS 转发给 `.10`

YunShu 隧道 DNS 本身**只对清单内域名返回 fake-IP**，其余域名返回真实 IP。
所以理论上 main-router 可以不做域名清单，直接把**所有** DNS 查询
`server = 192.168.10.10#53` 转发给 yunshu 容器：

- 优点：不需要维护 400 条清单，自动跟随控制面；
- 缺点：所有域名解析都依赖隧道 DNS 的可用性（现在 strict-order 的
  痛点原样保留），隧道未登录时全链路 DNS 超时。

**采用方案 A（域名清单）**：只有清单内域名依赖隧道，隔离性更好。

## 8. 验证清单（实施时按序跑）

1. **容器内路由**（登录后进 yunshu 容器）：
   - `ip route get 198.18.0.1` → `dev tun0`
   - `ip route get 192.168.10.1` → `dev eth0`（tun0 若接管默认路由，
     回包和加密包会被吞——R3S 文档 §2.2 的红线）
2. **main-router 路由**：`ip route get 198.18.0.1` →
   `via 192.168.10.10 dev lan`
3. **DNS 分流**：`dig @192.168.10.1 github.com +short` → `198.18.x.x`；
   `dig @192.168.10.1 github.com AAAA +short` → 空；
   `dig @192.168.10.1 baidu.com` → 真实公网 IP
4. **转发与 SNAT**：客户端 curl 清单内域名通；main-router 上
   `conntrack -L | grep 198.18` 看得到 hairpin 会话
5. **MTU**：`ping -M do -s 1472 <清单内域名解析出的 fake-IP>` 应失败
   （隧道 MTU 小），`-s 1372` 应通；不通则按 §4.4 补 clamp
6. **VM 验证边界**：`scripts/vm-test.sh` 能验路由/SNAT/容器启动/状态
   挂载（机制），**验不了** YunShu 登录态与真实分流（VM 里没有登录）——
   第 3、4 步必须上真机。

## 9. 与现方案对照

| | 现在（YunShu 在 main-router 里） | 拆分后 |
|---|---|---|
| YunShu 位置 | main-router 容器内的一组 systemd 服务 | 独立 yunshu 容器（`.10`） |
| 客户端 DNS 上游 | main-router 本机 dnsmasq，`strict-order`：隧道 DNS → 公网 | main-router 本机 dnsmasq，清单内 → `.10:53`，其余 → 公网 |
| fake-IP 引流 | main-router 内 `transit.nix` 路由 `198.18.0.0/15 dev tun0` | main-router 路由 `via .10` + hairpin SNAT；yunshu 容器内 `eth0↔tun0` 转发 |
| 隧道状态目录 | `/srv/state/router/yunshu`（`main-router.nix:51-60`） | `/var/lib/yunshu-proxy`（`yunshu-proxy.nix:28-31`） |
| DHCP | main-router | main-router（不变） |
| 隧道断开的故障面 | 全部 DNS 走公网兜底（慢） | 仅清单内域名解析失败 |
| 升级 main-router | 断隧道 | 不断隧道 |
