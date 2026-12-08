# 独立 YunShu + 3proxy 容器（与 main-router 的 YunShu 容器完全隔离）
#
# - 固定 LAN IP 192.168.10.10/24，固定 MAC 02:00:00:10:0a:01
# - 独立状态目录 /var/lib/yunshu-proxy（登录态持久化，不碰 main-router）
# - x86_64 payload（yunshu-nix/dist/yunshu-headless，2.3.10.30）
# - 容器内同时运行 YunShu headless + 3proxy（mixed HTTP/SOCKS，7890）
# - 登录页 8080，仅用于首次 SSO；之后 proxy 直接可用
{ inputs, lib, ... }:

let
  yunshu = inputs.yunshu-router;

  # YunShu 控制台里显示的设备名（guest hostname）
  deviceName = "qnap-yunshu-proxy";
in
{
  containers.yunshu-proxy = {
    autoStart = true;
    privateNetwork = true;
    enableTun = true;
    ephemeral = false;

    # 接入内网桥；固定 IP + 固定 MAC
    hostBridge = "br-lan";
    localAddress = "192.168.10.10/24";

    # 独立持久化状态：登录 token / 配置 / 日志都在这里
    bindMounts."/var/lib/yunshu" = {
      hostPath = "/var/lib/yunshu-proxy";
      isReadOnly = false;
    };

    config = { config, lib, pkgs, ... }: {
      imports = [
        (yunshu.outPath + "/modules/yunshu-headless.nix")
        (yunshu.outPath + "/modules/proxy.nix")
      ];

      system.stateVersion = "26.05";
      networking.hostName = deviceName;

      # 容器内 DNS：隧道 DNS 优先，未登录时用上游网关兜底
      networking.resolvconf.enable = false;
      environment.etc."resolv.conf".text = ''
        nameserver 10.251.1.1
        nameserver 192.168.10.1
      '';

      networking.defaultGateway = {
        address = "192.168.10.1";
        interface = "eth0";
      };

      # R3S l3 fake-IP：允许 eth0 <-> tun0 转发
      boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = 1;
        "net.ipv4.conf.all.rp_filter" = 0;
        "net.ipv4.conf.default.rp_filter" = 2;
        "net.ipv4.conf.all.send_redirects" = 0;
        "net.ipv4.conf.default.send_redirects" = 0;
      };

      # 不要加 eth0 masquerade：会改掉 tun0 回包的 Fake-IP 源地址
      networking.nftables.enable = true;
      networking.nftables.tables.l3-fakeip-forward = {
        family = "inet";
        content = ''
          chain forward {
            type filter hook forward priority filter; policy drop;
            iifname "eth0" oifname "tun0" accept
            iifname "tun0" oifname "eth0" ct state established,related accept
          }
        '';
      };

      # 固定 MAC：guest 内 systemd-networkd/udevd 未启用，
      # scripted networking 的 network-addresses-eth0 只负责 IP；
      # 用 oneshot 在地址配置完成后强制设置 MAC。
      networking.interfaces.eth0.macAddress = "02:00:00:10:0a:01";
      systemd.services.set-eth0-mac = {
        description = "Set fixed MAC address for eth0";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-addresses-eth0.service" ];
        before = [ "3proxy.service" "yunshu-daemon.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.iproute2}/bin/ip link set dev eth0 address 02:00:00:10:0a:01";
        };
      };

      services.yunshu = {
        enable = true;
        loginOnStart = true;
        loginHttpListen = "0.0.0.0";
        loginHttpPort = 8080;   # 首次 SSO 登录页
        proxy = {
          enable = true;
          listen = "0.0.0.0";
          listenPort = 7890;    # mixed HTTP/SOCKS，R3S 通过它接入
        };
      };

      # 给 R3S 提供 NAS YunShu 的 fake-IP DNS：
      # R3S 对 Google 域名的 DNS 查询指向 192.168.10.10:53，
      # 拿到的是 NAS YunShu 可映射的 fake-IP。
      services.dnsmasq = {
        enable = true;
        settings = {
          port = 53;
          "listen-address" = [ "192.168.10.10" ];
          "bind-interfaces" = true;
          "no-resolv" = true;
          server = [ "10.251.1.1" ];
          "cache-size" = 1000;
        };
      };

      networking.firewall.allowedTCPPorts = [ 8080 7890 53 ];
      networking.firewall.allowedUDPPorts = [ 53 ];
    };
  };

  # 宿主机上提前创建独立状态目录（bind mount 源）
  systemd.tmpfiles.rules = [
    "d /var/lib/yunshu-proxy 0755 root root -"
  ];
}
