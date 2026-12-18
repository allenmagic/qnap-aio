# 统一 sing-box 接入层：Tailscale / Headscale / WireGuard / Cloudflare Tunnel

> 状态：设计稿（2026-12-18）。未实施。与
> [`yunshu-split-container.md`](yunshu-split-container.md) 配套：YunShu
> 拆分后，**其余全部入站/隧道接入**由本方案统一收口。
>
> 目标：拆掉 `tailscale`（官方）、`ts-ecs`（aliyun headscale）、
> `wg-spoke`（WireGuard）三个 nspawn 容器，改用一个 **sing-box 容器**
> 承载全部 endpoint + inbound，拓扑对齐 NanoPi R3S 的
> `mode/yunshu/sing-box/config.json`。

## 1. 结论

**可行，且 R3S 已在生产验证**。R3S 的 `mode/yunshu/sing-box/config.json`
就是一个 sing-box 进程同时承载：

| 角色 | sing-box 配置段 | 对应现在 QNAP 的容器 |
|---|---|---|
| 官方 Tailscale | `endpoints[type=tailscale]` `ts-official` | `containers.tailscale`（`.4`） |
| aliyun headscale | `endpoints[type=tailscale]` `hs-aliyun` + `control_url` | `containers.ts-ecs`（`.7`） |
| Cloudflare Tunnel | `inbounds[type=cloudflared]` `cf-in` | `containers.cloudflared`（`.6`） |
| WireGuard | `endpoints[type=wireguard]`（R3S 未用，QNAP 需新增） | `containers.wg-spoke`（`.8`） |

合并后：**4 个容器 → 1 个容器**（外加拆分方案里的 yunshu 容器和 busybox
结构的 main-router，网关组最终 3 个容器）。

## 2. 为什么合并（收益）

1. **进程/FS 去重**：现在 4 个容器各有一份 NixOS 用户态（每个 ~几百 MB
   磁盘 + 每个独立的 systemd/nspawn 开销），合并后一份。R3S 的 `yunshu.md`
   明确写了"本模式不安装/启用独立 `tailscale`、`cloudflared` 进程"——
   合并是设计意图，不是权宜。
2. **接入面单一**：所有入站隧道（tailnet 入站、headscale 入站、
   Cloudflare 回源）在同一个 nftables 上下文里，规则不会互相打架。
   现在 `cloudflare-mesh.nix`/`tailscale.nix` 各自写一份
   `100.64.0.0/10 masquerade`，是同一个坑抄了三遍。
3. **状态目录集中**：`/srv/state/{tailscale,ts-ecs,cloudflared,...}` 合并成
   一个状态目录，备份成员不用逐个加。
4. **与 YunShu 拆分互补**：`yunshu-split-container.md` 里 main-router 只做
   DNS 分流，本方案把"其余隧道"也移出 main-router——最终 main-router 里
   **只剩 dnsmasq + 路由 + SNAT**，容器职责边界清晰。

## 3. 目标拓扑

```text
                       br-lan 192.168.10.0/24
                                │
     ┌──────────────────────────┼──────────────────────────┐
     │                          │                          │
┌────▼─────────┐      ┌─────────▼────────┐      ┌─────────▼────────┐
│ main-router  │      │ yunshu 容器 .10  │      │ sing-box 容器 .3 │
│ .1           │      │  tun0 / fake-IP  │      │  tailscale0      │  ← 官方 Tailscale
│ dnsmasq 分流 │      │  DNS .10:53      │      │  ts0 (headscale) │  ← aliyun headscale
│ 路由 + SNAT  │      │  eth0↔tun0 转发  │      │  wg0             │  ← WireGuard
└──────────────┘      └──────────────────┘      │  cf-in inbound   │  ← Cloudflare Tunnel
                                                └──────────────────┘
```

| 角色 | 地址 | 说明 |
|---|---|---|
| main-router | `192.168.10.1` | DHCP / DNS 入口 / 域名分流 / fake-IP 路由 / hairpin SNAT |
| sing-box 容器 | `192.168.10.3` | 全部入站隧道（tailscale / headscale / wg / cloudflared） |
| yunshu 容器 | `192.168.10.10` | YunShu 隧道 + fake-IP DNS（见配套文档） |

> `.3` 当前是释放状态（`docs/gateway.md` 开头注记），正好给 sing-box 容器。
> `.4`/`.5`/`.6`/`.7`/`.8` 全部释放，`INSTALL.md` 附录 A 需同步更新。

## 4. sing-box 配置（对齐 R3S）

### 4.1 容器形态

```nix
containers.sing-box = {
  autoStart = true;
  privateNetwork = true;
  enableTun = true;
  hostBridge = "br-lan";

  extraFlags = [
    "--load-credential=ts-authkey:${config.sops.secrets.tailscale-auth-key.path}"
    "--load-credential=hs-authkey:${config.sops.secrets.headscale-ecs-auth-key.path}"
    "--load-credential=wg-private:${config.sops.secrets.wg-spoke-private-key.path}"
    "--load-credential=wg-psk:${config.sops.secrets.wg-spoke-preshared-key.path}"
    "--load-credential=cf-token:${config.sops.secrets.cloudflared-token.path}"
  ];

  bindMounts = {
    # Tailscale / headscale 节点身份（免反复重新审批 subnet route）
    "/var/lib/sing-box/tailscale"  = { hostPath = "/srv/state/sing-box/tailscale";  isReadOnly = false; };
    "/var/lib/sing-box/headscale"  = { hostPath = "/srv/state/sing-box/headscale";  isReadOnly = false; };
  };

  config = { ... }: {
    environment.etc."resolv.conf".text = ''
      nameserver 223.5.5.5
      nameserver 119.29.29.29
    '';

    services.sing-box = {
      enable = true;
      settings = { ... };          # 见 4.2
    };
  };
};
```

### 4.2 config.json 骨架

```json
{
  "log": { "level": "error", "timestamp": true },

  "dns": { "strategy": "ipv4_only" },

  "inbounds": [
    {
      "type": "cloudflared",
      "tag": "cf-in",
      "token": "__CF_TOKEN__",
      "protocol": "quic",
      "edge_ip_version": 4,
      "ha_connections": 4
    }
  ],

  "endpoints": [
    {
      "type": "tailscale",
      "tag": "ts-official",
      "system_interface": true,
      "system_interface_name": "tailscale0",
      "state_directory": "/var/lib/sing-box/tailscale",
      "auth_key": "__TS_AUTH_KEY__",
      "hostname": "qnap-router-vm",
      "accept_routes": false,
      "advertise_routes": []
    },
    {
      "type": "tailscale",
      "tag": "hs-aliyun",
      "system_interface": true,
      "system_interface_name": "ts0",
      "state_directory": "/var/lib/sing-box/headscale",
      "auth_key": "__HS_AUTH_KEY__",
      "control_url": "https://hs-direct.allenmagic.cn:8443",
      "hostname": "qnap-router-vm-hs-ecs",
      "advertise_routes": ["192.168.10.0/24"]
    },
    {
      "type": "wireguard",
      "tag": "wg-spoke",
      "system_interface": true,
      "system_interface_name": "wg0",
      "address": ["10.8.0.3/32"],
      "private_key": "__WG_PRIVATE__",
      "peers": [
        {
          "public_key": "xp7Ix5+/FrDr25Yk/K6+L+cYXrpZKwlvWoTA8Va+fRg=",
          "pre_shared_key": "__WG_PSK__",
          "allowed_ips": ["10.8.0.0/24"],
          "endpoint": "47.117.59.163:443",
          "persistent_keepalive_interval": 25
        }
      ]
    }
  ],

  "outbounds": [ { "type": "direct", "tag": "direct-out" } ],

  "route": {
    "rules": [
      { "inbound": ["cf-in"], "action": "route", "outbound": "direct-out" }
    ],
    "auto_detect_interface": true,
    "final": "direct-out"
  }
}
```

> WireGuard endpoint 的字段名以 sing-box 实际版本为准（`address` / `addresses`、
> `persistent_keepalive_interval` 在 1.11/1.12 间有调整）。R3S 用
> `releases/latest` 下载，QNAP 侧建议在 Nix 里**固定版本**（见 §5）。

### 4.3 子网路由 / SNAT（三个坑合并成一条规则）

现在 `tailscale.nix`、`tailscale-ecs.nix`、`cloudflare-mesh.nix` 各写一份
"不是默认网关 → 回程必须 SNAT"。合并后**一条规则覆盖全部隧道网段**：

```nft
table ip sing-box-snat {
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    # Tailscale/Headscale 100.64.0.0/10 + WireGuard 10.8.0.0/24 + Mesh 100.96.0.0/12
    oifname "lan" ip saddr { 100.64.0.0/10, 10.8.0.0/24, 100.96.0.0/12 } masquerade
  }
}
```

（Cloudflare Mesh 目前在三处被禁用——`gateway/default.nix` 注释、`sops.nix`
留的 key——本方案把 `cloudflare-mesh` 一并收进 sing-box，启用与否只取决于
`inbounds` 里是否配 `mesh` 入口，不需要独立容器。）

### 4.4 出入站策略

- **入站**：三个 tunnel 都从容器**出站**建立（Tailscale/Headscale 主动连
  control plane、WireGuard spoke 主动连 hub、cloudflared 出站连边缘），
  宿主机/上游**不需要**任何端口转发。
- **转发**：`net.ipv4.ip_forward = 1` + `rp_filter = 0`（三个容器现在都有，
  合并后一处）。
- **DNS**：`/etc/resolv.conf` 写死公网 DNS（与现在三个容器一致，
  `CLAUDE.md` 的"靠 resolv.conf 保持直连"原则），**不要**指向 main-router
  的 `.1`——否则 tailnet 入站流量拿不到 fake-IP，会误走 YunShu 分流。

## 5. 与 R3S 的差异（QNAP 不能照抄的部分）

| 项 | R3S | QNAP 必须改 |
|---|---|---|
| 运行时 | host 网络 + podman（`yunshu.md`） | nspawn 容器 + `hostBridge = "br-lan"`，不能用 host 网络（会与 main-router 抢地址） |
| sing-box 版本 | `releases/latest`（构建期下载） | Nix 里**固定版本**（`pkgs.sing-box` 或 `pkgs.callPackage` 指定 tag），与 R3S 的 latest 行为不同，升级走 `nix flake update` |
| WireGuard | R3S 未用 | 新增 `wireguard` endpoint，字段名需按固定版本的 sing-box 校验 |
| Cloudflare Mesh | 未启用 | QNAP 现在被临时禁用（`gateway/default.nix`），启用时并入 sing-box |
| 状态持久化 | `-v /var/lib/yunshu`（host 网络） | nspawn `bindMounts`，源目录 `/srv/state/sing-box/...`（`/srv/state` 子卷，不进 NFS/Samba 导出） |

### 5.1 可选：给容器补一个 WAN 出口（macvlan）

`.3` 的 LAN 身份**不变**——它仍是 main-router 的 LAN 机器（广告 `192.168.10.0/24`
子网路由、被 `.1` 当 LAN 主机）。macvlan 只是让**隧道加密包直出上游**，
与现在 `tailscale.nix` 的 `macvlans = [ "wan:wan" ]` 同一个理由：

```nix
containers.sing-box = {
  # ... 现有配置 ...
  macvlans = [ "wan:wan" ];
};
```

| 接口 | 来源 | 用途 |
|---|---|---|
| `lan` | nspawn veth → `br-lan` | 内网可达；tailnet/headscale/WG 入站走这条 |
| `wan` | macvlan on 物理口 `wan` | 加密包直出，**不经 main-router 转发** |

**这是可用性优化，不是性能优化**：

- 网关挂掉时隧道仍存活（现在 `tailscale.nix` 头注释的理由）；
- 数据面省下的只是"加密包出口那一段"的 veth 穿越（µs 级，被加解密淹没）；
- 代价：多一个固定 MAC（`02:00:00:02:00:XX`）和上游一个 DHCP 租约；
- **不影响** §4.3 的 SNAT 规则——入站/回程仍然过 main-router，
  `100.64.0.0/10` 的 SNAT 照样要写。

不加 macvlan 完全能跑；加与不加都不改变"4 容器 → 1 容器"的结论。

### 5.2 "解耦"解在哪（别理解成数据面全绕开）

main-router 是客户端的网关，**client 侧流量绕不开它**。macvlan 解耦的是
"加密出口 + 控制面"这一段——main-router 重启时隧道不用重登、远程入站
仍然可达；而不是 client 的每个包都不经过 `.1`。

| 角色 | 过不过 main-router |
|---|---|
| tailnet / headscale / WG 的**入站**（远程 → LAN 服务） | 必经 `.1`（客户端默认网关） |
| 隧道**加密出站**（容器 → 上游控制面/对端） | 加 macvlan 后直出 `wan`；不加则经 `.1` |
| 子网路由的**回程**（LAN 主机 → 100.64/10） | 必经 `.1`（`100.64.0.0/10 masquerade` 规则所在），与 macvlan 无关 |

## 6. 拆掉的容器与释放的地址

| 容器 | 现文件 | 现地址 | 处置 |
|---|---|---|---|
| `tailscale` | `modules/gateway/tailscale.nix` | `.4` | 删除；身份迁入 sing-box `state_directory` |
| `ts-ecs` | `modules/gateway/tailscale-ecs.nix` | `.7` | 删除；同上（`hs-aliyun` endpoint） |
| `wg-spoke` | `modules/gateway/wg-spoke.nix` | `.8` | 删除；迁入 `wireguard` endpoint |
| `cloudflared` | `modules/gateway/cloudflared.nix` | `.6` | 删除；迁入 `cf-in` inbound |
| `cloudflare-mesh`（已禁用） | `modules/gateway/cloudflare-mesh.nix` | `.5` | 随 sing-box 恢复，不再独立 |
| **新增** `sing-box` | — | **`.3`** | 承接上面全部 |

### 6.1 迁移顺序（不能一次性删）

1. **先起 sing-box 容器**（`.3`），**只配 `cf-in` inbound**——Cloudflare
   Tunnel 最无状态：cloudflared-token 重新注册即重建连接，旧 `cloudflared`
   容器先留着，确认 `.3` 的回源（ingress 指向 `.2:端口`）通。
2. **迁 headscale**（`ts-ecs` → `hs-aliyun`）：把 `/srv/state/ts-ecs/headscale`
   拷到 `/srv/state/sing-box/headscale`，停旧容器、起新的。节点身份在 state
   目录里，不需要重新审批广告的 `192.168.10.0/24`。
3. **迁官方 Tailscale**（`tailscale` → `ts-official`）：`/srv/state/tailscale/official`
   → `/srv/state/sing-box/tailscale`。`tsAuthKey` 仅在首次注册需要。
4. **迁 WireGuard**（`wg-spoke` → `wireguard`）：私钥/PSK 已经在 sops 里，
   拷出凭据配置到新容器即可。
5. **最后删旧容器**：每迁完一个，`systemctl stop container@<旧名>` 观察
   24h，确认无回退需求再删文件。

### 6.2 保持不变的

- **sops 密钥**：`tailscale-auth-key` / `headscale-ecs-auth-key` /
  `wg-spoke-*-key` / `cloudflared-token` / `cloudflare-mesh-token` **全部
  保留**，只改 `restartUnits`（`container@tailscale` → `container@sing-box` 等）。
- **宿主 veth 命名**：nspawn 容器名 `sing-box` 会生成 `vb-sing-box` 宿主
  veth，**12 字符 < 15**（`ts-ecs.nix` 头注释的截断坑不会触发）。
- **状态备份成员**：`modules/services/backup.nix` 的 `/srv/state` 整目录
  备份已覆盖，新增 `/srv/state/sing-box` 无需加成员。

## 7. 风险

1. **单点集中**：4 个容器合成 1 个，sing-box 崩了所有隧道一起断。
   缓解：`Restart=on-failure` + `RestartSec`（R3S 的 systemd unit 已有），
   以及各 tunnel 独立的 state 目录——崩溃重启不需要重登。
2. **版本差异**：R3S 用 `releases/latest`，QNAP 固定版本——WireGuard
   endpoint 的字段名要按固定版本核对（§4.2 注记），否则启动报解析错误。
3. **迁移窗口**：headscale 的节点身份（`tailscaled.state`）必须原样拷贝；
   拷错会触发重新注册，广告路由要在 headscale 面板重新批。
4. **cloudflared 的 `no-autoupdate`**：R3S 的 `cf-in` 由 sing-box 内置
   实现，没有 `no-autoupdate` 概念——QNAP 现在的手写 unit 里有这个参数，
   迁移后丢失（由 Nix 管版本，不需要自动更新）。
5. **与 YunShu 拆分的先后**：两份文档都是"main-router 只做 DNS 分流"，
   **没有强依赖**，可独立做。但建议先做 YunShu 拆分（`yunshu-split-container.md`）
   把 main-router 的 `vpns.yunshu` 换掉，再做本方案——否则本方案里的
   `.3` 地址分配要等 main-router 的 `vpn` 契约腾出位置。

## 8. 验证清单

1. **容器起来**：`systemctl status container@sing-box`；`nixos-container run sing-box -- ip -br addr`
   应看到 `lan`、`tailscale0`、`ts0`、`wg0`、`cf-in` 关联的接口。
2. **Tailscale 官方**：`tailscale -i`（进容器）显示已连接；`tailscale status`
   里 NAS 的 tailnet 地址与旧实例一致（state 目录拷贝正确）。
3. **headscale**：`tailscale --socket=/run/sing-box/headscale.sock` 或容器内
   `tailscale status --json | jq .ControlURL` 应是 `hs-direct...:8443`。
4. **WireGuard**：`wg show wg0` 有最近握手（`latest handshake` < 2min）。
5. **Cloudflare Tunnel**：`dig gitea.allenmagic.cn @1.1.1.1` 到公网；
   `curl -sI https://gitea.allenmagic.cn` 200，且回源 IP 在 sing-box 容器日志里。
6. **SNAT**：LAN 主机 `curl` 一个 tailnet 地址（如 `100.x.x.x`），
   sing-box 容器 `conntrack -L | grep 100.64` 看得到 hairpin 会话。
7. **回滚**：任一 tunnel 不通时，`systemctl start container@<旧名>`
   （旧文件保留到迁移窗口结束）即可恢复。

## 9. 与现方案对照

| | 现在 | 统一 sing-box 后 |
|---|---|---|
| 容器数（网关组） | main-router + tailscale + ts-ecs + wg-spoke + cloudflared（+cloudflare-mesh 禁用） | main-router + sing-box + yunshu |
| 隧道接入 | 4 个容器各写一份 systemd + nftables | 1 个 sing-box，config.json 声明 |
| SNAT 规则 | 3 份 `100.64.0.0/10 masquerade` 抄写 | 1 条覆盖所有隧道网段 |
| 状态目录 | `/srv/state/{tailscale,ts-ecs,cloudflared}` | `/srv/state/sing-box/{tailscale,headscale}` |
| 备份成员 | `/srv/state` 整目录（不变） | 同左 |
| 升级方式 | 每个容器独立 `nixos-rebuild` | 一次 `nix flake update` 升级 sing-box |
