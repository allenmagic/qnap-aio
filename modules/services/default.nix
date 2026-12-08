{ config, lib, ... }:

let
  # 这些服务把监听地址钉在宿主地址（.2，br-lan）上，而该地址由 networkd 配置、
  # 可能晚于服务启动。不排序的话开机会以 "cannot assign requested address" 失败，
  # 而且两种失败都不会自愈：navidrome 以 0 退出（Restart=on-failure 不触发），
  # webdav 撞 start-limit。
  # 原来的诱因是 macvlan 要等 lan 出 carrier（实测差约 3 秒）；换 bridge 后这条
  # 大概率不再触发，但保留排序没有代价。
  bindToShim = [
    "aria2"
    "ezbookkeeping"
    "gitea"
    "glance"
    "navidrome"
    "openlist"
    "qbittorrent"
    "syncthing"
    "vaultwarden"
    "webdav"
  ];
in
{
  imports = [
    ./samba.nix
    ./nfs.nix
    ./syncthing.nix
    # 音乐服务端：Navidrome（2026-09-14 从 gonic 回退，gonic 功能支持不足）。
    # 前端 feishin 独立成文件，两种服务端共用。
    # 切回 gonic：把下面这行换成 ./music.nix
    #            （注意两者的数据库互不兼容，切换后会重新扫描）
    ./music-navidrome.nix
    # ./music.nix   # 剔除（不引用）：gonic 配置保留在 services/music.nix，
    #               # 需要恢复时取消注释，并屏蔽上面的 ./music-navidrome.nix
    ./feishin.nix
    ./beszel.nix
    ./glance.nix
    ./yunshu-proxy.nix
    ./backup.nix
    ./downloads.nix
    # 网盘聚合（百度/阿里/夸克/GDrive）：Web UI + WebDAV
    ./openlist.nix
    ./webdav.nix
    # 自建 Git 托管：内网 HTTP + 公网经 cloudflared 隧道
    ./gitea.nix
    # 密码库：Bitwarden 兼容，公网经 cloudflared 隧道
    ./vaultwarden.nix
    # 独立 PostgreSQL 集群（目前无服务使用）
    ./postgresql.nix
    # 照片上传/浏览：官方 OCI 镜像，Podman 运行；上传需 HTTPS 或 localhost
    ./chronoframe.nix
    # 个人记账：SQLite + 内置 MCP server
    ./ezbookkeeping.nix
    # 本机 agent harness：Web UI 直接暴露在 br-lan（3080）
    ./deepseek-harness.nix
    # cockpit 已删除（含其 9090 端口放行）：系统 Web 管理改用 SSH +
    # services/glance.nix 的仪表盘
    # YunShu 透明网关已移出 services/：容器化后归到
    # modules/gateway/main-router.nix
  ];

  systemd.services = lib.genAttrs bindToShim (name: {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
  });
}
