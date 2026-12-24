# Sing-box Linux 多协议综合节点管理脚本

轻量的 Sing-box 多协议节点与多出口路由管理脚本，支持 Reality、Hysteria2、TUIC、AnyTLS、WARP、原生 Psiphon、原生 OpenVPN 和自定义代理出站。

> 核心统一使用 [hxzl666/singbox-rust](https://github.com/hxzl666/singbox-rust)，安装/更新时自动解析并跟随该仓库的最新 release，不钉死版本。更新逻辑按数值逐段比较版本，永不降级；已装版本高于最新 release 时（包括 force 更新）会保留现有核心。OpenVPN 与 Psiphon 均由 singbox-rust 原生出站承载；不下载、不启动 Mihomo 或外部 Psiphon 客户端。
>
> 更新核心前会在 `/etc/s-box/backups/<时间戳>/` 备份 sing-box 二进制和 `sb.json`。下载包必须与对应 release 的 `SHA256SUMS.txt` 哈希一致；校验失败不安装。新核心版本或配置校验失败时自动恢复旧二进制和配置。

## OpenVPN 节点池

支持 VPN Gate 按国家分类筛选、导入本地 `.ovpn` 文件或目录、粘贴配置或 Base64。解析 `remote`、`proto`、`cipher`、`auth`、内嵌或文件路径 CA/证书/密钥、`tls-auth`、`tls-crypt`、`key-direction`、`server_name`、`tun-mtu` 与 `auth-user-pass`，生成 singbox-rust 原生 `openvpn` 出站。多节点组使用 sing-box `selector` + `urltest` 实现手动选择和自动容灾，不再创建外部进程或本地 SOCKS 转发服务。可以编辑、删除节点组；旧 Mihomo 服务/运行目录迁移时只清理运行残留，保留 `.ovpn` 源文件及节点组元数据。

## Psiphon

主节点与国家副节点均使用 singbox-rust 原生 `psiphon` 出站。切换国家、启停和重载仅更新 `sb.json` 并重启 sing-box，不启动外部 `psiphon-tunnel-core`。升级迁移不会删除 Psiphon 实例配置元数据。

## Cloudflare Argo

Argo 隧道使用 [hxzl666/cloudflared-rust](https://github.com/hxzl666/cloudflared-rust)，安装/更新时自动跟随该仓库的最新 release，永不降级；已装版本高于最新 release 时（包括 force 更新）保留现有核心。下载资产先比对对应 release 的 `SHA256SUMS.txt`，替换前备份旧核心，新核心版本校验失败时自动回滚。

## 安装

以 root 在 Linux 服务器运行：

```bash
bash <(curl -Ls https://raw.githubusercontent.com/hxzl666/singbox/main/install.sh)
```

安装后输入 `sb` 打开管理菜单；`sb restart` 重启 Sing-box 并同步副节点配置。

## 卸载

```bash
bash <(curl -Ls https://raw.githubusercontent.com/hxzl666/singbox/main/uninstall.sh)
```

卸载脚本会停用 Mihomo/外部 Psiphon 遗留服务并移除其服务定义、二进制与运行数据。用户 `.ovpn` 文件、节点组元数据及 Psiphon 实例配置会保留。
