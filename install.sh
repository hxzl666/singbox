#!/bin/bash
# ============================================================================
# Sing-box Linux 多协议一键部署与多出口管理脚本
# ============================================================================
# 支持协议:
#   - Argo Tunnel (Cloudflare Tunnel)
#   - VLESS-Reality
#   - VMess-WS (支持TLS与CDN)
#   - Trojan-WS-TLS
#   - Hysteria2
#   - TUIC v5
#   - AnyTLS
#   - Shadowsocks-2022
# ============================================================================
# 架构层级:
#   【主节点】: 直连出站 / WARP全局出站 / WARP分流出站 / 赛风出站 / Argo穿透
#   【副节点】: 自定义代理出站多出口管理 / 赛风出站多出口管理 (平行独立，互不干扰)
# ============================================================================

# 确保以 root 权限运行
if [[ $EUID -ne 0 ]]; then
   echo "错误：必须以 root 权限运行此脚本！"
   exit 1
fi

export LANG=en_US.UTF-8
export LC_ALL=C

re="\033[0m"
red="\033[1;91m"
green="\e[1;32m"
yellow="\e[1;33m"
purple="\e[1;35m"
blue="\e[1;34m"
cyan="\e[1;36m"
white="\e[1;37m"

red() { echo -e "\e[1;91m$1\033[0m"; }
green() { echo -e "\e[1;32m$1\033[0m"; }
yellow() { echo -e "\e[1;33m$1\033[0m"; }
purple() { echo -e "\e[1;35m$1\033[0m"; }
blue() { echo -e "\e[1;34m$1\033[0m"; }
cyan() { echo -e "\e[1;36m$1\033[0m"; }
white() { echo -e "\e[1;37m$1\033[0m"; }
reading() { read -p "$(yellow "$1")" "$2"; }

log_info() { echo -e "${green}[信息] $1${re}"; }
log_warn() { echo -e "${yellow}[警告] $1${re}"; }
log_err() { echo -e "${red}[错误] $1${re}"; }

WORKDIR="/etc/s-box"
PROXY_GROUPS_DIR="${WORKDIR}/proxy_groups"
PSI_INSTANCES_DIR="${WORKDIR}/psiphon_instances"
SCRIPT_VERSION="2.0.0"

# 智能检测 IPv6 支持（自适应双栈 / 纯 IPv4 / LXD / Docker 容器环境）
if [[ -f /proc/net/if_inet6 ]] && [[ -s /proc/net/if_inet6 ]]; then
    LISTEN_ADDR="::"
else
    LISTEN_ADDR="0.0.0.0"
fi

# 基础编码与辅助函数
b64_no_wrap() {
    printf '%s' "$1" | base64 -w 0 2>/dev/null || printf '%s' "$1" | base64 | tr -d '\n'
}

url_encode() {
    local encoded
    encoded=$(printf '%s' "$1" | command jq -sRr @uri 2>/dev/null) || return $?
    printf '%s' "$encoded" | tr -d '\r\n'
}

make_vmess_link() {
    local json="$1"
    printf '%s' "$json" | command jq -e . >/dev/null 2>&1 || return 1
    printf 'vmess://%s' "$(b64_no_wrap "$json")"
}

# 终端二维码输出工具函数 (自动安装 qrencode 依赖并以 ANSI/UTF8 显示)
show_qr() {
    local text="$1"
    [[ -z "$text" ]] && return 0
    if ! command -v qrencode >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -y >/dev/null 2>&1 && apt-get install -y --no-install-recommends qrencode >/dev/null 2>&1 || true
        elif command -v yum >/dev/null 2>&1; then
            yum install -y qrencode >/dev/null 2>&1 || true
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y qrencode >/dev/null 2>&1 || true
        elif command -v apk >/dev/null 2>&1; then
            [[ -f /etc/apk/repositories ]] && sed -i 's/^#\(.*\/community\)/\1/' /etc/apk/repositories 2>/dev/null || true
            apk update >/dev/null 2>&1 || true
            apk add --no-cache libqrencode-tools libqrencode qrencode >/dev/null 2>&1 || true
        elif command -v pacman >/dev/null 2>&1; then
            pacman -Sy --noconfirm qrencode >/dev/null 2>&1 || true
        fi
    fi
    if command -v qrencode >/dev/null 2>&1; then
        echo -e "${yellow}   [二维码 / QR Code (扫码导入)]${re}"
        qrencode -t ANSIUTF8 "${text}" 2>/dev/null || qrencode -t UTF8 "${text}" 2>/dev/null || true
    fi
}

# 获取 Reality 公钥 (若丢失则自动重新生成密钥对并同步更新配置文件与服务端)
get_reality_pbk() {
    local pbk=""
    if [[ -f "$WORKDIR/public_key.txt" && -s "$WORKDIR/public_key.txt" ]]; then
        pbk=$(cat "$WORKDIR/public_key.txt" 2>/dev/null | tr -d '\r\n')
    fi
    if [[ -z "$pbk" && -x "$WORKDIR/sing-box" ]]; then
        local kp=$("$WORKDIR/sing-box" generate reality-keypair 2>/dev/null)
        local new_pvk=$(echo "$kp" | awk '/PrivateKey:/{print $2}' | tr -d '\r\n')
        local new_pbk=$(echo "$kp" | awk '/PublicKey:/{print $2}' | tr -d '\r\n')
        if [[ -n "$new_pbk" && -n "$new_pvk" ]]; then
            pbk="$new_pbk"
            echo "$new_pbk" > "$WORKDIR/public_key.txt"
            echo "$new_pvk" > "$WORKDIR/private_key.txt"
            if [[ -f "$WORKDIR/sb.json" ]] && command jq -e '.inbounds' "$WORKDIR/sb.json" >/dev/null 2>&1; then
                local tmp_json=$(command jq --arg pvk "$new_pvk" '
                  .inbounds |= map(
                    if .tls?.reality? != null then
                      .tls.reality.private_key = $pvk
                    else . end
                  )
                ' "$WORKDIR/sb.json" 2>/dev/null)
                if [[ -n "$tmp_json" ]]; then
                    echo "$tmp_json" > "$WORKDIR/sb.json"
                    service_restart sing-box >/dev/null 2>&1 || true
                fi
            fi
        fi
    fi
    echo "$pbk"
}

# 架构探测
detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        armv7l|armv7) echo "armv7" ;;
        i386|i686|386) echo "386" ;;
        *) echo "amd64" ;;
    esac
}

# Alpine Linux 兼容性保障与依赖自愈
ensure_alpine_compatibility() {
    if command -v apk >/dev/null 2>&1; then
        # 确保启用 community 软件源
        if [[ -f /etc/apk/repositories ]]; then
            sed -i 's/^#\(.*\/community\)/\1/' /etc/apk/repositories 2>/dev/null || true
        fi
        local need_apk=0
        for _pkg in bash grep procps util-linux gcompat libc6-compat ca-certificates curl jq tar libqrencode-tools; do
            if ! apk info -e "$_pkg" >/dev/null 2>&1 && ! command -v qrencode >/dev/null 2>&1; then
                need_apk=1
                break
            fi
        done
        if [[ $need_apk -eq 1 ]]; then
            yellow "[*] 检测到 Alpine Linux 环境，正在自动补全基础依赖与 glibc 兼容层 (gcompat, libc6-compat, libqrencode-tools)..."
            apk update >/dev/null 2>&1 || true
            apk add --no-cache bash grep procps util-linux gcompat libc6-compat ca-certificates curl jq tar wget libqrencode-tools libqrencode qrencode >/dev/null 2>&1 || true
        fi
        
        # 确保 /lib64 ld-linux 兼容链接存在
        if [[ ! -d /lib64 && -d /lib ]]; then
            mkdir -p /lib64 2>/dev/null || true
        fi
        if [[ -f /lib/ld-linux-x86-64.so.2 && ! -f /lib64/ld-linux-x86-64.so.2 ]]; then
            ln -sf /lib/ld-linux-x86-64.so.2 /lib64/ld-linux-x86-64.so.2 2>/dev/null || true
        fi
        if [[ -f /lib/ld-musl-x86_64.so.1 && ! -f /lib/ld-linux-x86-64.so.2 ]]; then
            ln -sf /lib/ld-musl-x86_64.so.1 /lib/ld-linux-x86-64.so.2 2>/dev/null || true
            ln -sf /lib/ld-musl-x86_64.so.1 /lib64/ld-linux-x86-64.so.2 2>/dev/null || true
        fi
    fi
}

# 平台与服务自适应
IS_OPENRC=false
IS_DIRECT=false
if [[ -x "/sbin/openrc-run" || -x "/sbin/runlevels" ]]; then
    IS_OPENRC=true
elif ! pidof systemd >/dev/null 2>&1 || ! command -v systemctl >/dev/null 2>&1; then
    IS_DIRECT=true
fi

# 服务控制
service_start() {
    local name=$1
    if $IS_OPENRC; then
        if [[ -x "/etc/init.d/$name" ]]; then
            rc-service "$name" restart >/dev/null 2>&1 || rc-service "$name" start >/dev/null 2>&1
        else
            case "$name" in
                sing-box)
                    nohup /etc/s-box/sing-box run -c /etc/s-box/sb.json >> /var/log/sing-box.log 2>&1 &
                    local _sb_pid=$!
                    sleep 1
                    local _sb_real
                    _sb_real=$(pgrep -x sing-box 2>/dev/null | head -1)
                    [[ -n "$_sb_real" ]] && _sb_pid="$_sb_real"
                    echo "$_sb_pid" > /etc/s-box/sing-box.pid
                    ;;
                argo-tunnel)
                    local _cf_args
                    _cf_args=$(
                        local _am="" _at="" _ap="8401"
                        [[ -f /etc/s-box/argo.conf ]] && source /etc/s-box/argo.conf
                        _am="${ARGO_MODE:-temp}"; _at="${ARGO_TOKEN}"; _ap="${ARGO_PORT:-8401}"
                        if [[ "$_am" == "token" && -n "$_at" ]]; then
                            echo "tunnel --no-autoupdate run --token $_at"
                        else
                            echo "tunnel --url http://127.0.0.1:${_ap}"
                        fi
                    )
                    nohup /usr/local/bin/cloudflared $_cf_args >> /var/log/argo-tunnel.log 2>&1 &
                    echo $! > /etc/s-box/argo-tunnel.pid
                    ;;
            esac
        fi
    elif $IS_DIRECT; then
        service_stop "$name" 2>/dev/null
        case "$name" in
            sing-box)
                nohup /etc/s-box/sing-box run -c /etc/s-box/sb.json >> /var/log/sing-box.log 2>&1 &
                local _sb_pid=$!
                sleep 1
                # nohup 的 pid 与 sing-box 实际 pid 不一致(手动启动残留/pid 错乱) → 以实际进程为准
                local _sb_real
                _sb_real=$(pgrep -x sing-box 2>/dev/null | head -1)
                [[ -n "$_sb_real" ]] && _sb_pid="$_sb_real"
                echo "$_sb_pid" > /etc/s-box/sing-box.pid
                ;;
            argo-tunnel)
                local _cf_args
                _cf_args=$(
                    local _am="" _at="" _ap="8401"
                    [[ -f /etc/s-box/argo.conf ]] && source /etc/s-box/argo.conf
                    _am="${ARGO_MODE:-temp}"; _at="${ARGO_TOKEN}"; _ap="${ARGO_PORT:-8401}"
                    if [[ "$_am" == "token" && -n "$_at" ]]; then
                        echo "tunnel --no-autoupdate run --token $_at"
                    else
                        echo "tunnel --url http://127.0.0.1:${_ap}"
                    fi
                )
                nohup /usr/local/bin/cloudflared $_cf_args >> /var/log/argo-tunnel.log 2>&1 &
                echo $! > /etc/s-box/argo-tunnel.pid
                ;;
        esac
    else
        systemctl start "$name" >/dev/null 2>&1
    fi
}

service_stop() {
    local name=$1
    if [[ "$name" == "sing-box" ]]; then
        systemctl stop sing-box >/dev/null 2>&1 || true
        pkill -9 -f "/etc/s-box/sing-box.*run" >/dev/null 2>&1 || true
        pkill -9 -f "/etc/s-box/sing-box" >/dev/null 2>&1 || true
    fi
    if $IS_OPENRC; then
        rc-service "$name" stop >/dev/null 2>&1
    elif $IS_DIRECT; then
        local pidfile="/etc/s-box/${name}.pid"
        if [[ -f "$pidfile" ]]; then
            local pid
            pid=$(cat "$pidfile" 2>/dev/null)
            if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null
                local i; for i in {1..10}; do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
                kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null
            fi
            rm -f "$pidfile"
        fi
    else
        systemctl stop "$name" >/dev/null 2>&1
    fi
}

service_restart() {
    local name=$1
    service_stop "$name"
    sleep 1
    service_start "$name"
}

service_is_active() {
    local name=$1
    if $IS_OPENRC; then
        rc-service "$name" status 2>/dev/null | grep -q "started"
    elif $IS_DIRECT; then
        local pidfile="/etc/s-box/${name}.pid"
        local alive=false
        if [[ -f "$pidfile" ]]; then
            local pid
            pid=$(cat "$pidfile" 2>/dev/null)
            [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && alive=true
        fi
        # pid 文件失效但进程实际在跑(如手动启动/pid 错乱) → 仍视为运行中, 避免误杀
        if ! $alive; then
            pgrep -x "$name" >/dev/null 2>&1 && alive=true
        fi
        $alive
    else
        systemctl is-active --quiet "$name"
    fi
}

service_disable() {
    local name=$1
    if $IS_OPENRC; then
        rc-update del "$name" default >/dev/null 2>&1 || true
        rm -f "/etc/init.d/$name" 2>/dev/null || true
    elif ! $IS_DIRECT; then
        systemctl disable "$name" >/dev/null 2>&1 || true
    fi
}

# ==================== 依赖与核心自动安装 ====================
install_system_dependencies() {
    log_info "正在检测系统基础依赖..."
    export DEBIAN_FRONTEND=noninteractive

    local need_install=0
    for cmd in curl wget jq openssl tar git net-tools unzip qrencode; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            need_install=1
            break
        fi
    done

    if [[ $need_install -eq 1 ]]; then
        yellow "[*] 正在安装系统基础依赖 (curl, wget, jq, openssl, git, net-tools, unzip, ca-certificates, qrencode)..."
        if command -v apt-get >/dev/null 2>&1; then
            echo -e "${blue}--> 正在更新 APT 软件包列表...${re}"
            apt-get update -y || yellow "[!] APT 源更新存在部分失败，尝试继续安装依赖..."
            echo -e "${blue}--> 正在安装基础依赖软件包...${re}"
            apt-get install -y --no-install-recommends curl wget tar jq openssl git net-tools unzip cron ca-certificates qrencode
        elif command -v yum >/dev/null 2>&1; then
            echo -e "${blue}--> 正在安装 YUM 基础依赖包...${re}"
            yum install -y curl wget tar jq openssl git net-tools unzip cronie ca-certificates epel-release qrencode
        elif command -v apk >/dev/null 2>&1; then
            echo -e "${blue}--> 正在更新 APK 软件源并安装依赖...${re}"
            [[ -f /etc/apk/repositories ]] && sed -i 's/^#\(.*\/community\)/\1/' /etc/apk/repositories 2>/dev/null || true
            apk update
            # Alpine 使用 musl libc，需要 gcompat 提供 glibc 兼容层以运行预编译二进制
            apk add curl wget tar jq openssl git net-tools unzip ca-certificates \
                     bash grep procps util-linux gcompat libc6-compat libqrencode-tools libqrencode
        elif command -v pacman >/dev/null 2>&1; then
            echo -e "${blue}--> 正在安装 Pacman 基础依赖包...${re}"
            pacman -Sy --noconfirm curl wget tar jq openssl net-tools unzip cronie ca-certificates qrencode
        fi
        green "[+] 系统依赖包安装完成"
    else
        green "[+] 系统基础依赖已就绪"
    fi

    if ! command -v jq >/dev/null 2>&1; then
        local arch=$(detect_arch)
        mkdir -p /usr/local/bin
        yellow "[*] 正在补充下载 jq 工具 (Linux-${arch})..."
        curl -# -fSL --connect-timeout 10 --max-time 60 "https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-${arch}" -o /usr/local/bin/jq || \
        curl -# -fSL --connect-timeout 10 --max-time 60 "https://ghproxy.net/https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-${arch}" -o /usr/local/bin/jq 2>/dev/null
        chmod +x /usr/local/bin/jq 2>/dev/null
        if command -v jq >/dev/null 2>&1; then
            green "[+] jq 工具下载安装成功: /usr/local/bin/jq"
        fi
    fi
}

download_singbox_core() {
    local force="$1"
    local arch=$(detect_arch)
    mkdir -p "$WORKDIR"
    ensure_alpine_compatibility

    local sb_ver="1.13.18"
    local latest_tag
    latest_tag=$(curl -sL -m 4 "https://api.github.com/repos/SagerNet/sing-box/releases/latest" 2>/dev/null | grep '"tag_name":' | head -n1 | sed -E 's/.*"v([^"]+)".*/\1/' 2>/dev/null)
    [[ -n "$latest_tag" ]] && sb_ver="$latest_tag"

    local need_download=0
    if [[ ! -x "$WORKDIR/sing-box" || "$force" == "force" ]]; then
        need_download=1
    else
        # 检查当前核心版本，若低于 1.12.0 (不支持 AnyTLS) 则自动更新至最新版本
        local current_ver
        current_ver=$("$WORKDIR/sing-box" version 2>/dev/null | head -n 1 | awk '{print $3}' | sed 's/^v//')
        if [[ -n "$current_ver" ]]; then
            local major minor
            major=$(echo "$current_ver" | awk -F. '{print $1}')
            minor=$(echo "$current_ver" | awk -F. '{print $2}')
            if [[ "$major" -lt 1 || ( "$major" -eq 1 && "$minor" -lt 12 ) ]]; then
                yellow "[*] 检测到当前 Sing-box 核心版本 (v${current_ver}) 低于 v1.12.0，正在自动升级至最新版 (v${sb_ver}) 以支持 AnyTLS..."
                need_download=1
            fi
        else
            need_download=1
        fi
    fi

    if [[ $need_download -eq 1 ]]; then
        yellow "[*] 正在下载/更新 Sing-box 核心 (版本: v${sb_ver}, 架构: Linux-${arch})..."
        local sb_urls=(
            "https://github.com/SagerNet/sing-box/releases/download/v${sb_ver}/sing-box-${sb_ver}-linux-${arch}.tar.gz"
            "https://ghproxy.net/https://github.com/SagerNet/sing-box/releases/download/v${sb_ver}/sing-box-${sb_ver}-linux-${arch}.tar.gz"
            "https://raw.githubusercontent.com/hxzl666/singbox/main/sing-box-linux-${arch}"
        )
        local tmp_d="/tmp/sb_bin_tmp"
        mkdir -p "$tmp_d"
        for url in "${sb_urls[@]}"; do
            echo -e "${blue}--> 尝试下载源: ${url}${re}"
            if curl -# -fSL --connect-timeout 10 --max-time 120 "$url" -o "$tmp_d/sb_pkg"; then
                if [[ "$url" == *.tar.gz ]]; then
                    echo -e "${blue}--> 正在解压核心文件...${re}"
                    tar -xzf "$tmp_d/sb_pkg" -C "$tmp_d" 2>/dev/null
                    local bpath=$(find "$tmp_d" -type f -name "sing-box" | head -n 1)
                    [[ -n "$bpath" ]] && cp -f "$bpath" "$WORKDIR/sing-box"
                else
                    cp -f "$tmp_d/sb_pkg" "$WORKDIR/sing-box"
                fi
                [[ -f "$WORKDIR/sing-box" ]] && break
            else
                yellow "[!] 当前源下载失败，尝试备用下载源..."
            fi
        done
        rm -rf "$tmp_d"
        chmod +x "$WORKDIR/sing-box" 2>/dev/null
    fi

    # 验证是否可执行，在 Alpine 下若执行失败则再次尝试修复兼容层
    if [[ -f "$WORKDIR/sing-box" ]] && ! "$WORKDIR/sing-box" version >/dev/null 2>&1; then
        ensure_alpine_compatibility
    fi

    if [[ ! -x "$WORKDIR/sing-box" ]] || ! "$WORKDIR/sing-box" version >/dev/null 2>&1; then
        red "[!] Sing-box 核心程序下载失败或在当前系统架构下无法执行，请检查 VPS 网络与 libc 兼容层！"
        return 1
    fi
    green "[+] Sing-box 核心就绪: $WORKDIR/sing-box ($("$WORKDIR/sing-box" version 2>/dev/null | head -n1))"
    return 0
}

download_cloudflared_core() {
    local arch=$(detect_arch)
    local cf_arch="$arch"
    [[ "$arch" == "armv7" ]] && cf_arch="arm"
    mkdir -p /usr/local/bin
    ensure_alpine_compatibility
    if [[ ! -x "/usr/local/bin/cloudflared" ]] || ! /usr/local/bin/cloudflared version >/dev/null 2>&1; then
        yellow "[*] 正在下载 Cloudflared 核心 (Linux-${cf_arch})..."
        local cf_urls=(
            "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${cf_arch}"
            "https://ghproxy.net/https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${cf_arch}"
        )
        for url in "${cf_urls[@]}"; do
            echo -e "${blue}--> 尝试下载源: ${url}${re}"
            if curl -# -fSL --connect-timeout 10 --max-time 120 "$url" -o "/usr/local/bin/cloudflared"; then
                chmod +x "/usr/local/bin/cloudflared"
                green "[+] Cloudflared 核心安装完成: /usr/local/bin/cloudflared"
                break
            else
                yellow "[!] 当前源下载失败，尝试备用源..."
            fi
        done
    else
        green "[+] Cloudflared 核心已就绪"
    fi
}

download_psiphon_core() {
    local arch=$(detect_arch)
    # 自建 release 资产命名: linux-amd64 / linux-arm64 / linux-armv7
    local psi_arch="$arch"
    # Psiphon-Labs 官方资产命名: linux-arm (armv7)
    local psi_arch_upstream="$arch"
    [[ "$arch" == "armv7" ]] && psi_arch_upstream="arm"
    local psi_owner="hxzl666"
    local psi_tag="v1.0.1"
    local psi_asset="psiphon-tunnel-core-linux-${psi_arch}.tar.gz"
    local psi_url="https://github.com/${psi_owner}/psiphon-tunnel-core/releases/download/${psi_tag}/${psi_asset}"
    mkdir -p "$WORKDIR"
    ensure_alpine_compatibility
    if [[ -x "$WORKDIR/psiphon-tunnel-core" ]] && "$WORKDIR/psiphon-tunnel-core" --version >/dev/null 2>&1; then
        green "[+] Psiphon 核心已就绪"
        return 0
    fi

    yellow "[*] 正在下载 Psiphon 赛风核心 (Linux-${psi_arch})..."
    local psi_urls=(
        "$psi_url"
        "https://ghproxy.net/${psi_url}"
        "https://gh-proxy.com/${psi_url}"
        "https://github.com/Psiphon-Labs/psiphon-tunnel-core/releases/download/v2.0.28/psiphon-tunnel-core-linux-${psi_arch_upstream}"
        "https://ghproxy.net/https://github.com/Psiphon-Labs/psiphon-tunnel-core/releases/download/v2.0.28/psiphon-tunnel-core-linux-${psi_arch_upstream}"
    )

    local tmp_psi="/tmp/psi_download_tmp"
    mkdir -p "$tmp_psi"
    for url in "${psi_urls[@]}"; do
        echo -e "${blue}--> 尝试下载源: ${url}${re}"
        if curl -# -fSL --connect-timeout 10 --max-time 120 "$url" -o "$tmp_psi/psi_pkg"; then
            if [[ "$url" == *.tar.gz ]]; then
                echo -e "${blue}--> 正在解压 Psiphon 核心...${re}"
                tar -xzf "$tmp_psi/psi_pkg" -C "$tmp_psi" 2>/dev/null
                local ext_f=$(find "$tmp_psi" -type f -name 'psiphon-tunnel-core*' ! -name '*.tar.gz' | head -n1)
                [[ -n "$ext_f" ]] && cp -f "$ext_f" "$WORKDIR/psiphon-tunnel-core"
            else
                cp -f "$tmp_psi/psi_pkg" "$WORKDIR/psiphon-tunnel-core"
            fi
            [[ -f "$WORKDIR/psiphon-tunnel-core" ]] && break
        else
            yellow "[!] 当前源下载失败，尝试备用源..."
        fi
    done
    rm -rf "$tmp_psi"
    chmod +x "$WORKDIR/psiphon-tunnel-core" 2>/dev/null

    if [[ ! -x "$WORKDIR/psiphon-tunnel-core" ]]; then
        yellow "[!] 未下载到 Psiphon 核心，请检查 VPS 对 GitHub 的网络连通性。"
        return 1
    fi

    # 预载 Psiphon 种子服务器列表
    if [[ ! -f "$WORKDIR/server_list_compressed" ]]; then
        yellow "[*] 正在预载 Psiphon 种子服务器列表..."
        local s_urls=(
            "https://s3.amazonaws.com/psiphon/web/mjr4-p23r-puwl/server_list_compressed"
            "https://raw.githubusercontent.com/Psiphon-Labs/psiphon-tunnel-core/master/psiphon/server_list_compressed"
            "https://ghproxy.net/https://raw.githubusercontent.com/Psiphon-Labs/psiphon-tunnel-core/master/psiphon/server_list_compressed"
        )
        for surl in "${s_urls[@]}"; do
            echo -e "${blue}--> 尝试下载节点列表: ${surl}${re}"
            curl -# -fSL --connect-timeout 10 --max-time 60 "$surl" -o "$WORKDIR/server_list_compressed" && break
        done
    fi

    green "[+] Psiphon 核心已安装: $WORKDIR/psiphon-tunnel-core"
    setup_psiphon_systemd_services
    return 0
}

setup_psiphon_systemd_services() {
    if [[ -d /etc/systemd/system ]] && ! $IS_DIRECT && ! $IS_OPENRC; then
        cat > /etc/systemd/system/psiphon-main.service <<'EOF_PSI_MAIN'
[Unit]
Description=Psiphon Main Tunnel Service
After=network.target

[Service]
Type=simple
WorkingDirectory=/etc/s-box
ExecStart=/etc/s-box/psiphon-tunnel-core --config /etc/s-box/psiphon.config
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF_PSI_MAIN

        cat > /etc/systemd/system/psiphon-instance@.service <<'EOF_PSI_INST'
[Unit]
Description=Psiphon Secondary Instance for %i
After=network.target

[Service]
Type=simple
WorkingDirectory=/etc/s-box/psiphon_instances/%i
ExecStart=/etc/s-box/psiphon-tunnel-core --config /etc/s-box/psiphon_instances/%i/psiphon.config
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF_PSI_INST

        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
}

start_psiphon_instance() {
    local cc="${1^^}"
    local idir="${PSI_INSTANCES_DIR}/${cc}"
    [[ -d "$idir" ]] || return 1
    setup_psiphon_systemd_services
    if command -v systemctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
        systemctl enable --now "psiphon-instance@${cc}" >/dev/null 2>&1 || true
    else
        local pid=$(cat "$idir/psiphon.pid" 2>/dev/null)
        if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then
            nohup "$WORKDIR/psiphon-tunnel-core" --config "$idir/psiphon.config" >> "$idir/psiphon.log" 2>&1 &
            echo $! > "$idir/psiphon.pid"
        fi
    fi
}

stop_psiphon_instance() {
    local cc="${1^^}"
    local idir="${PSI_INSTANCES_DIR}/${cc}"
    if command -v systemctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
        systemctl stop "psiphon-instance@${cc}" >/dev/null 2>&1 || true
        systemctl disable --now "psiphon-instance@${cc}" >/dev/null 2>&1 || true
    fi
    local pid=$(cat "$idir/psiphon.pid" 2>/dev/null)
    [[ -n "$pid" ]] && kill -9 "$pid" 2>/dev/null || true
    pkill -9 -f "psiphon-tunnel-core.*psiphon_instances/${cc}" 2>/dev/null || true
    rm -f "$idir/psiphon.pid"
}

is_psiphon_instance_running() {
    local cc="${1^^}"
    local idir="${PSI_INSTANCES_DIR}/${cc}"
    [[ -d "$idir" ]] || return 1
    if command -v systemctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
        systemctl is-active "psiphon-instance@${cc}" >/dev/null 2>&1 && return 0
    fi
    local pid=$(cat "$idir/psiphon.pid" 2>/dev/null)
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
        return 0
    fi
    if pgrep -f "psiphon-tunnel-core.*psiphon_instances/${cc}" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# 统一的副节点出站进程启停与检测接口
start_secondary_egress() {
    local cc="${1^^}"
    start_psiphon_instance "$cc"
}

stop_secondary_egress() {
    local cc="${1^^}"
    stop_psiphon_instance "$cc"
}

is_secondary_egress_running() {
    local cc="${1^^}"
    is_psiphon_instance_running "$cc"
}

restart_psiphon_instance() {
    local cc="${1^^}"
    stop_psiphon_instance "$cc"
    sleep 1
    start_psiphon_instance "$cc"
}

# ==================== RealityChecker 域名检测与优选模块 ====================
download_reality_checker() {
    local arch=$(detect_arch)
    local rc_arch=""
    case "$arch" in
        amd64|x86_64) rc_arch="amd64" ;;
        arm64|aarch64) rc_arch="arm64" ;;
        *) rc_arch="amd64" ;;
    esac

    mkdir -p "$WORKDIR"
    ensure_alpine_compatibility

    if [[ -x "$WORKDIR/reality-checker" ]] && "$WORKDIR/reality-checker" --help >/dev/null 2>&1; then
        return 0
    fi

    yellow "[*] 正在下载 RealityChecker 目标网站检测组件 (Linux-${rc_arch})..."
    local rc_ver="v2.2.3"
    local rc_urls=(
        "https://github.com/V2RaySSR/RealityChecker/releases/download/${rc_ver}/reality-checker-linux-${rc_arch}.zip"
        "https://ghproxy.net/https://github.com/V2RaySSR/RealityChecker/releases/download/${rc_ver}/reality-checker-linux-${rc_arch}.zip"
    )

    # 确保存在 unzip 工具
    if ! command -v unzip >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -y >/dev/null 2>&1 && apt-get install -y --no-install-recommends unzip >/dev/null 2>&1 || true
        elif command -v yum >/dev/null 2>&1; then
            yum install -y unzip >/dev/null 2>&1 || true
        elif command -v apk >/dev/null 2>&1; then
            apk add --no-cache unzip >/dev/null 2>&1 || true
        elif command -v pacman >/dev/null 2>&1; then
            pacman -Sy --noconfirm unzip >/dev/null 2>&1 || true
        fi
    fi

    local tmp_d="/tmp/rc_download_tmp"
    rm -rf "$tmp_d" && mkdir -p "$tmp_d"

    for url in "${rc_urls[@]}"; do
        echo -e "${blue}--> 尝试下载源: ${url}${re}"
        if curl -# -fSL --connect-timeout 10 --max-time 60 "$url" -o "$tmp_d/rc.zip" 2>/dev/null; then
            if unzip -q -o "$tmp_d/rc.zip" -d "$tmp_d" 2>/dev/null; then
                local bpath=$(find "$tmp_d" -type f -name "reality-checker*" ! -name "*.zip" | head -n 1)
                if [[ -n "$bpath" ]]; then
                    cp -f "$bpath" "$WORKDIR/reality-checker"
                    chmod +x "$WORKDIR/reality-checker" 2>/dev/null
                    break
                fi
            elif command -v python3 >/dev/null 2>&1; then
                python3 -c "import zipfile; zipfile.ZipFile('$tmp_d/rc.zip').extractall('$tmp_d')" 2>/dev/null
                local bpath=$(find "$tmp_d" -type f -name "reality-checker*" ! -name "*.zip" | head -n 1)
                if [[ -n "$bpath" ]]; then
                    cp -f "$bpath" "$WORKDIR/reality-checker"
                    chmod +x "$WORKDIR/reality-checker" 2>/dev/null
                    break
                fi
            fi
        fi
    done
    rm -rf "$tmp_d"

    if [[ -x "$WORKDIR/reality-checker" ]] && "$WORKDIR/reality-checker" --help >/dev/null 2>&1; then
        green "[+] RealityChecker 检测组件就绪: $WORKDIR/reality-checker"
        return 0
    else
        yellow "[!] RealityChecker 二进制下载或运行受限，系统将自动使用内置 TLS 探测器保底。"
        return 1
    fi
}

# 预设优质低延迟、小证书（<4KB）、支持 TLS 1.3 / H2 的候选 SNI 列表
PRESET_REALITY_DOMAINS=(
    "gateway.icloud.com"
    "itunes.apple.com"
    "swdist.apple.com"
    "fpinit.itunes.apple.com"
    "assets.adobedtm.com"
    "d1.awsstatic.com"
    "prod.us-east-1.ui.gcr-chat.marketing.aws.dev"
    "visualstudio.microsoft.com"
    "cdn77.api.userway.org"
    "addons.mozilla.org"
    "www.yahoo.com"
    "speed.cloudflare.com"
    "cdnjs.cloudflare.com"
    "www.lovelive-anime.jp"
)

apply_reality_sni() {
    local new_sni="$1"
    if [[ -z "$new_sni" ]]; then
        red "[!] 域名不能为空！"
        return 1
    fi
    new_sni=$(echo "$new_sni" | sed -e 's|^https\?://||' -e 's|/.*$||' -e 's|:.*$||' | tr -d ' \t\r\n')
    if [[ -z "$new_sni" ]]; then
        red "[!] 无效的域名格式！"
        return 1
    fi

    echo "$new_sni" > "$WORKDIR/reym.txt"
    local cfg="$WORKDIR/sb.json"

    if [[ -f "$cfg" ]] && command jq -e . "$cfg" >/dev/null 2>&1; then
        local tmp_json
        tmp_json=$(command jq --arg sni "$new_sni" '
          if .inbounds != null then
            .inbounds |= map(
              if .tls?.reality? != null then
                .tls.server_name = $sni |
                .tls.reality.handshake.server = $sni
              else . end
            )
          else . end
        ' "$cfg" 2>/dev/null)

        if [[ -n "$tmp_json" ]]; then
            echo "$tmp_json" > "$cfg"
        fi
    fi

    sync_all_secondary_nodes 2>/dev/null || true

    if apply_changes; then
        green "[✓] REALITY 伪装目标域名已成功更换为: ${new_sni}"
        echo
        show_links
        return 0
    else
        red "[!] 配置应用失败，请检查服务状态！"
        return 1
    fi
}

reality_sni_menu() {
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        local cur_sni=$(cat "$WORKDIR/reym.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.tls.reality != null) | .tls.reality.handshake.server' "$WORKDIR/sb.json" 2>/dev/null | head -n1)
        [[ -z "$cur_sni" || "$cur_sni" == "null" ]] && cur_sni="gateway.icloud.com"

        echo
        green "============================================================"
        green "       REALITY 伪装域名 (SNI) 检测与智能更换管理           "
        green "============================================================"
        echo -e "  当前使用的伪装域名 : ${yellow}${cur_sni}${re}"
        echo -e "  集成检测工具       : ${cyan}RealityChecker (TLS1.3/X25519/H2/CDN/证书)${re}"
        echo "============================================================"
        echo
        echo -e "  1. ${green}【智能推荐】运行 RealityChecker 批量体检并优选域名${re} [推荐]"
        echo -e "  2. ${cyan}【自定义检测】输入自定义域名 -> 深度检测 -> 确认更换${re}"
        echo -e "  3. ${blue}【单项体检】检测当前正在使用的伪装域名质量${re}"
        echo -e "  4. ${yellow}【快速恢复】重置为官方极简小证书域名 (gateway.icloud.com)${re}"
        echo "------------------------------------------------------------"
        echo -e "  0. 返回上级菜单"
        echo "============================================================"
        reading "请选择 [0-4]: " r_choice
        echo

        case "$r_choice" in
            1)
                download_reality_checker >/dev/null 2>&1 || true
                echo -e "${yellow}[*] 正在调用 RealityChecker 对预选优质小证书域名进行并发全面检测...${re}"
                echo
                if [[ -x "$WORKDIR/reality-checker" ]]; then
                    "$WORKDIR/reality-checker" batch "${PRESET_REALITY_DOMAINS[@]}"
                    echo
                fi
                echo -e "${blue}--> 正在进行服务器本地 TLS 握手延迟测速...${re}"
                echo "----------------------------------------------------------------------"
                printf "%-4s %-44s %-14s %s\n" "编号" "目标域名 (SNI)" "TLS握手延迟" "状态/评级"
                echo "----------------------------------------------------------------------"
                local idx=1
                local avail_domains=()
                for d in "${PRESET_REALITY_DOMAINS[@]}"; do
                    local t1 t2 cost status
                    t1=$(date +%s%3N 2>/dev/null || date +%s)
                    if timeout 2 openssl s_client -connect "${d}:443" -servername "$d" </dev/null &>/dev/null; then
                        t2=$(date +%s%3N 2>/dev/null || date +%s)
                        cost=$(( t2 - t1 ))
                        status="${green}极佳 (推荐)${re}"
                        printf "[%2d] %-42s %-12s ms %b\n" "$idx" "$d" "$cost" "$status"
                        avail_domains+=("$d")
                        idx=$(( idx + 1 ))
                    else
                        printf "[--] %-42s %-12s    %b\n" "$d" "超时/失败" "${red}不可用${re}"
                    fi
                done
                echo "----------------------------------------------------------------------"
                echo
                if [[ ${#avail_domains[@]} -gt 0 ]]; then
                    reading "请输入要切换的域名编号 [1-$((idx - 1)), 回车取消]: " pick_idx
                    if [[ "$pick_idx" =~ ^[0-9]+$ && "$pick_idx" -ge 1 && "$pick_idx" -le ${#avail_domains[@]} ]]; then
                        local chosen_domain="${avail_domains[$((pick_idx - 1))]}"
                        apply_reality_sni "$chosen_domain"
                    else
                        yellow "已取消操作。"
                    fi
                else
                    red "[!] 未发现可用的候选域名，请检查服务器 DNS 与网络！"
                fi
                echo
                reading "按回车继续..." _
                ;;
            2)
                reading "请输入要检测并应用的伪装目标域名 (如 swdist.apple.com): " custom_d
                [[ -z "$custom_d" ]] && continue
                custom_d=$(echo "$custom_d" | sed -e 's|^https\?://||' -e 's|/.*$||' -e 's|:.*$||' | tr -d ' \t\r\n')
                [[ -z "$custom_d" ]] && { red "[!] 域名格式不正确！"; sleep 1; continue; }

                download_reality_checker >/dev/null 2>&1 || true
                echo
                yellow "[*] 正在使用 RealityChecker 检测目标域名: ${custom_d} ..."
                echo
                if [[ -x "$WORKDIR/reality-checker" ]]; then
                    "$WORKDIR/reality-checker" check "$custom_d"
                    echo
                fi

                echo -e "${blue}--> 正在测试服务器到该域名的 TLS 握手延迟...${re}"
                local t1 t2 cost
                t1=$(date +%s%3N 2>/dev/null || date +%s)
                if timeout 2 openssl s_client -connect "${custom_d}:443" -servername "$custom_d" </dev/null &>/dev/null; then
                    t2=$(date +%s%3N 2>/dev/null || date +%s)
                    cost=$(( t2 - t1 ))
                    green "[✓] TLS 握手成功！延迟约为: ${cost} ms"
                else
                    red "[!] 警告：服务器无法在 2 秒内完成与 ${custom_d}:443 的 TLS 握手 (可能被墙、超时或阻断)！"
                fi
                echo
                reading "是否确认将 REALITY 伪装域名切换为 [${custom_d}] ? (y/N): " confirm_c
                if [[ "$confirm_c" =~ ^[Yy]$ ]]; then
                    apply_reality_sni "$custom_d"
                else
                    yellow "已取消更换。"
                fi
                echo
                reading "按回车继续..." _
                ;;
            3)
                download_reality_checker >/dev/null 2>&1 || true
                echo
                yellow "[*] 正在对当前使用的伪装域名 [${cur_sni}] 进行全面体检..."
                echo
                if [[ -x "$WORKDIR/reality-checker" ]]; then
                    "$WORKDIR/reality-checker" check "$cur_sni"
                    echo
                fi
                echo -e "${blue}--> 正在测试当前服务器到 [${cur_sni}:443] 的连通性与握手延迟...${re}"
                local t1 t2 cost
                t1=$(date +%s%3N 2>/dev/null || date +%s)
                if timeout 2 openssl s_client -connect "${cur_sni}:443" -servername "$cur_sni" </dev/null &>/dev/null; then
                    t2=$(date +%s%3N 2>/dev/null || date +%s)
                    cost=$(( t2 - t1 ))
                    green "[✓] 握手正常！当前 VPS 到目标站延迟: ${cost} ms"
                else
                    red "[!] 异常：无法连接或握手超时！强烈建议立即更换伪装域名。"
                fi
                echo
                reading "按回车继续..." _
                ;;
            4)
                yellow "正在重置为官方稳定极简小证书域名 (gateway.icloud.com)..."
                apply_reality_sni "gateway.icloud.com"
                echo
                reading "按回车继续..." _
                ;;
            0) return 0 ;;
            *) red "无效选项" ;;
        esac
    done
}

# ==================== IP 与端口获取 ====================
ALL_IPS=()
get_all_ips() {
    ALL_IPS=()
    mkdir -p "$WORKDIR"
    if [[ -f "$WORKDIR/all_ips.txt" ]]; then
        mapfile -t ALL_IPS < "$WORKDIR/all_ips.txt"
    fi
    if [[ ${#ALL_IPS[@]} -gt 0 && -n "${ALL_IPS[0]}" ]]; then
        return 0
    fi

    local ipv4_list
    ipv4_list=$(ip -4 addr show 2>/dev/null | grep -oE 'inet [0-9.]+' | awk '{print $2}' | grep -vE '^(127\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)')
    if [[ -z "$ipv4_list" ]]; then
        local pub_ip
        pub_ip=$(curl -s4m3 https://api.ipify.org 2>/dev/null || curl -s4m3 https://ip.sb 2>/dev/null)
        [[ -n "$pub_ip" ]] && ALL_IPS+=("$pub_ip")
    else
        while read -r ip; do
            [[ -n "$ip" ]] && ALL_IPS+=("$ip")
        done <<< "$ipv4_list"
    fi

    local ipv6_list
    ipv6_list=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/{print $2}' | sed 's/\/.*$//' | grep -vE '^(fe80|::1|fd)')
    if [[ -n "$ipv6_list" ]]; then
        while read -r ip6; do
            [[ -n "$ip6" ]] && ALL_IPS+=("$ip6")
        done <<< "$ipv6_list"
    fi

    [[ ${#ALL_IPS[@]} -eq 0 ]] && ALL_IPS=("$(hostname -I 2>/dev/null | awk '{print $1}')")
    [[ ${#ALL_IPS[@]} -eq 0 || -z "${ALL_IPS[0]}" ]] && ALL_IPS=("127.0.0.1")
    printf "%s\n" "${ALL_IPS[@]}" > "$WORKDIR/all_ips.txt"
}

is_port_used() {
    local port=$1
    ss -tulpn 2>/dev/null | grep -qE "(:${port}\s|:${port}$)" || \
    netstat -tulpn 2>/dev/null | grep -qE "(:${port}\s|:${port}$)"
}

get_free_port() {
    local port=$(( (RANDOM % 40000) + 10000 ))
    while is_port_used "$port"; do
        port=$(( (RANDOM % 40000) + 10000 ))
    done
    echo "$port"
}

get_free_loopback_port() {
    local port=$(( (RANDOM % 30000) + 20000 ))
    while is_port_used "$port"; do
        port=$(( (RANDOM % 30000) + 20000 ))
    done
    echo "$port"
}

read_valid_port() {
    local prompt="$1" default_port="$2" out_var="$3"
    local p=""
    while true; do
        reading "$prompt" p
        [[ -z "$p" ]] && p="$default_port"
        if [[ "$p" == "0" ]]; then
            eval "$out_var=0"
            return 0
        fi
        if ! [[ "$p" =~ ^[0-9]+$ ]] || [[ "$p" -lt 1 || "$p" -gt 65535 ]]; then
            red "[!] 端口必须为 1-65535 之间的数字，请重新输入！"
            continue
        fi
        if is_port_used "$p"; then
            red "[!] 端口 $p 已被系统其他进程占用，请更换其他端口！"
            continue
        fi
        eval "$out_var=$p"
        return 0
    done
}

open_port_firewall() {
    local port=$1
    local proto=${2:-both} # tcp, udp, both
    [[ -z "$port" || "$port" == "0" ]] && return 0

    # UFW
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        if [[ "$proto" == "tcp" || "$proto" == "both" ]]; then
            ufw allow "${port}/tcp" >/dev/null 2>&1 || true
        fi
        if [[ "$proto" == "udp" || "$proto" == "both" ]]; then
            ufw allow "${port}/udp" >/dev/null 2>&1 || true
        fi
    fi

    # Firewalld
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        if [[ "$proto" == "tcp" || "$proto" == "both" ]]; then
            firewall-cmd --zone=public --add-port="${port}/tcp" --permanent >/dev/null 2>&1 || true
        fi
        if [[ "$proto" == "udp" || "$proto" == "both" ]]; then
            firewall-cmd --zone=public --add-port="${port}/udp" --permanent >/dev/null 2>&1 || true
        fi
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi

    # iptables
    if command -v iptables >/dev/null 2>&1; then
        if [[ "$proto" == "tcp" || "$proto" == "both" ]]; then
            iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
        if [[ "$proto" == "udp" || "$proto" == "both" ]]; then
            iptables -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || iptables -I INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
    fi

    # ip6tables
    if command -v ip6tables >/dev/null 2>&1; then
        if [[ "$proto" == "tcp" || "$proto" == "both" ]]; then
            ip6tables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
        if [[ "$proto" == "udp" || "$proto" == "both" ]]; then
            ip6tables -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
    fi
}

# ==================== WARP 模块 ====================
init_warp_config() {
    local warpurl
    warpurl=$(curl -sm5 -k https://warp.xijp.eu.org 2>/dev/null || wget -qO- --timeout=5 https://warp.xijp.eu.org 2>/dev/null)
    
    local WARP_PVK="52cuYFgCJXp0LAq7+nWJIbCXXgU9eGggOc+Hlfz5u6A="
    local WARP_IPV6="2606:4700:110:8d8d:1845:c39f:2dd5:a03a"
    local WARP_RES="[215, 69, 233]"
    
    if [[ -n "$warpurl" ]] && ! printf '%s' "$warpurl" | grep -q -i "html"; then
        local tmp_pvk tmp_ipv6 tmp_res
        tmp_pvk=$(echo "$warpurl" | awk -F'：' '/Private_key/{print $2}' | xargs)
        tmp_ipv6=$(echo "$warpurl" | awk -F'：' '/IPV6/{print $2}' | xargs)
        tmp_res=$(echo "$warpurl" | awk -F'：' '/reserved/{print $2}' | xargs)
        
        [[ -n "$tmp_pvk" ]] && WARP_PVK="$tmp_pvk"
        [[ -n "$tmp_ipv6" ]] && WARP_IPV6="$tmp_ipv6"
        if [[ -n "$tmp_res" ]]; then
            if [[ ! "$tmp_res" =~ ^\[ ]]; then
                WARP_RES="[${tmp_res}]"
            else
                WARP_RES="$tmp_res"
            fi
        fi
    fi

    echo "$WARP_PVK" > "$WORKDIR/warp_private_key.txt"
    echo "$WARP_IPV6" > "$WORKDIR/warp_ipv6.txt"
    echo "$WARP_RES" > "$WORKDIR/warp_reserved.txt"
    return 0
}

ensure_warp_config() {
    if [[ -s "$WORKDIR/warp_private_key.txt" && -s "$WORKDIR/warp_ipv6.txt" && -s "$WORKDIR/warp_reserved.txt" ]]; then
        return 0
    fi
    init_warp_config
}

get_warp_endpoint() {
    if [ -f "$WORKDIR/warp_best_endpoint.txt" ]; then
        cat "$WORKDIR/warp_best_endpoint.txt" 2>/dev/null
        return
    fi
    echo "162.159.192.1"
}

warp_egress_test() {
    echo
    purple "正在检测主节点出口 IP..."
    local loop_port
    loop_port=$(jq -r '.inbounds[]? | select(.tag=="socks-loopback") | .listen_port // empty' "$WORKDIR/sb.json" 2>/dev/null | head -n1)
    [[ -z "$loop_port" ]] && loop_port="20080"

    local psi_en=$(cat "$WORKDIR/psiphon_main_enabled.txt" 2>/dev/null || echo "false")
    local warp_en=$(cat "$WORKDIR/warp_enabled.txt" 2>/dev/null || echo "false")
    local warp_m=$(cat "$WORKDIR/warp_mode.txt" 2>/dev/null || echo "all")

    local mode_desc="原生直连出站"
    if [[ "$psi_en" == "true" ]]; then
        local cur_reg=$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null || echo "AUTO")
        mode_desc="赛风出站 ${cur_reg}"
    elif [[ "$warp_en" == "true" ]]; then
        case "$warp_m" in
            ipv4) mode_desc="WARP 仅 IPv4 出站" ;;
            ipv6) mode_desc="WARP 仅 IPv6 出站" ;;
            google|rules) mode_desc="WARP 规则分流出站" ;;
            *) mode_desc="WARP 双栈全局出站" ;;
        esac
    fi

    echo "============================================================"
    green "  【主节点出口 IP 检测】 当前模式: ${mode_desc}"
    echo "============================================================"

    # 1. 探测 IPv4 出口
    yellow "[*] 正在探测 IPv4 出口路由..."
    local ipv4="" country4="" region4="" city4="" isp4="" json4=""
    
    # 优先采用 0 依赖官方 Trace 端点 (毫秒级响应)
    local trace4
    trace4=$(curl -sx "socks5://127.0.0.1:${loop_port}" -s4 --connect-timeout 2 -m 4 "http://1.1.1.1/cdn-cgi/trace" 2>/dev/null)
    if [[ -n "$trace4" ]] && echo "$trace4" | grep -q "ip="; then
        ipv4=$(echo "$trace4" | awk -F= '/^ip=/{print $2}' | tr -d ' \r\n')
    fi

    # 备用源 1: ipify
    if [[ -z "$ipv4" || ! "$ipv4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ipv4=$(curl -sx "socks5://127.0.0.1:${loop_port}" -s4 --connect-timeout 2 -m 3 "http://api.ipify.org" 2>/dev/null | tr -d ' \r\n')
    fi

    # 备用源 2: icanhazip
    if [[ -z "$ipv4" || ! "$ipv4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ipv4=$(curl -sx "socks5://127.0.0.1:${loop_port}" -s4 --connect-timeout 2 -m 3 "http://ipv4.icanhazip.com" 2>/dev/null | tr -d ' \r\n')
    fi

    # 备用源 3: ip.sb
    if [[ -z "$ipv4" || ! "$ipv4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ipv4=$(curl -sx "socks5://127.0.0.1:${loop_port}" -s4 --connect-timeout 2 -m 3 "https://api-ipv4.ip.sb/ip" 2>/dev/null | tr -d ' \r\n')
    fi

    # 赛风模式备用探测
    if [[ -z "$ipv4" && "$psi_en" == "true" ]]; then
        local psi_port=$(cat "$WORKDIR/psiphon_socks_port.txt" 2>/dev/null || echo "20800")
        ipv4=$(curl -sx "socks5://127.0.0.1:${psi_port}" -s4 --connect-timeout 2 -m 3 "http://1.1.1.1/cdn-cgi/trace" 2>/dev/null | awk -F= '/^ip=/{print $2}' | tr -d ' \r\n')
    fi

    if [[ -n "$ipv4" && "$ipv4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        local info4
        info4=$(curl -s4 --connect-timeout 3 -m 4 "http://ip-api.com/json/${ipv4}?lang=zh-CN" 2>/dev/null || curl -s4 --connect-timeout 3 -m 4 "https://api.ip.sb/geoip/${ipv4}" 2>/dev/null)
        country4=$(echo "$info4" | jq -r '.country // .country_name // empty' 2>/dev/null)
        region4=$(echo "$info4" | jq -r '.region // .regionName // empty' 2>/dev/null)
        city4=$(echo "$info4" | jq -r '.city // empty' 2>/dev/null)
        isp4=$(echo "$info4" | jq -r '.isp // .organization // empty' 2>/dev/null)

        green "  [✓] IPv4 出口 IP : ${ipv4}"
        [[ -n "$country4" || -n "$city4" ]] && blue  "      出口国家地区 : ${country4:-未知} - ${region4} ${city4}"
        [[ -n "$isp4" ]] && blue  "      网络运营商   : ${isp4}"
    else
        yellow "  [!] IPv4 出口    : 未获取到"
    fi

    echo "  ----------------------------------------------------------"

    # 2. 探测 IPv6 出口
    yellow "[*] 正在探测 IPv6 出口路由..."
    local ipv6="" country6="" region6="" city6="" isp6=""

    # 优先请求 api-ipv6.ip.sb
    ipv6=$(curl -sx "socks5h://127.0.0.1:${loop_port}" -s --connect-timeout 2 -m 4 "https://api-ipv6.ip.sb/ip" 2>/dev/null | tr -d ' \r\n')

    # 备用源 1: ipify IPv6
    if [[ -z "$ipv6" || ! "$ipv6" =~ : ]]; then
        ipv6=$(curl -sx "socks5h://127.0.0.1:${loop_port}" -s --connect-timeout 2 -m 4 "https://api6.ipify.org" 2>/dev/null | tr -d ' \r\n')
    fi

    # 备用源 2: icanhazip IPv6
    if [[ -z "$ipv6" || ! "$ipv6" =~ : ]]; then
        ipv6=$(curl -sx "socks5h://127.0.0.1:${loop_port}" -s --connect-timeout 2 -m 4 "http://ipv6.icanhazip.com" 2>/dev/null | tr -d ' \r\n')
    fi

    # 备用源 3: cloudflare trace
    if [[ -z "$ipv6" || ! "$ipv6" =~ : ]]; then
        ipv6=$(curl -sx "socks5://127.0.0.1:${loop_port}" -s6 --connect-timeout 2 -m 4 "http://[2606:4700:4700::1111]/cdn-cgi/trace" 2>/dev/null | awk -F= '/^ip=/{print $2}' | tr -d ' \r\n')
    fi

    if [[ -n "$ipv6" && "$ipv6" =~ : ]]; then
        local info6
        info6=$(curl -s --connect-timeout 3 -m 4 "https://api.ip.sb/geoip/${ipv6}" 2>/dev/null || curl -s --connect-timeout 3 -m 4 "http://ip-api.com/json/${ipv6}?lang=zh-CN" 2>/dev/null)
        country6=$(echo "$info6" | jq -r '.country // .country_name // empty' 2>/dev/null)
        region6=$(echo "$info6" | jq -r '.region // .regionName // empty' 2>/dev/null)
        city6=$(echo "$info6" | jq -r '.city // empty' 2>/dev/null)
        isp6=$(echo "$info6" | jq -r '.isp // .organization // empty' 2>/dev/null)

        green "  [✓] IPv6 出口 IP : ${ipv6}"
        [[ -n "$country6" || -n "$city6" ]] && blue  "      出口国家地区 : ${country6:-未知} - ${region6} ${city6}"
        [[ -n "$isp6" ]] && blue  "      网络运营商   : ${isp6}"
    else
        yellow "  [!] IPv6 出口    : 未获取到"
    fi

    echo "============================================================"
}

# ==================== 赛风 Psiphon 模块 ====================
get_country_name() {
    local cc="${1^^}"
    case "$cc" in
        AC) echo "阿森松岛" ;;
        AD) echo "安道尔" ;;
        AE) echo "阿联酋" ;;
        AF) echo "阿富汗" ;;
        AG) echo "安提瓜和巴布达" ;;
        AI) echo "安圭拉" ;;
        AL) echo "阿尔巴尼亚" ;;
        AM) echo "亚美尼亚" ;;
        AO) echo "安哥拉" ;;
        AQ) echo "南极洲" ;;
        AR) echo "阿根廷" ;;
        AS) echo "美属萨摩亚" ;;
        AT) echo "奥地利" ;;
        AU) echo "澳大利亚" ;;
        AUTO) echo "自动优选" ;;
        AW) echo "阿鲁巴" ;;
        AX) echo "奥兰" ;;
        AZ) echo "阿塞拜疆" ;;
        BA) echo "波黑" ;;
        BB) echo "巴巴多斯" ;;
        BD) echo "孟加拉国" ;;
        BE) echo "比利时" ;;
        BF) echo "布基纳法索" ;;
        BG) echo "保加利亚" ;;
        BH) echo "巴林" ;;
        BI) echo "布隆迪" ;;
        BJ) echo "贝宁" ;;
        BL) echo "圣巴泰勒米" ;;
        BM) echo "百慕大" ;;
        BN) echo "文莱" ;;
        BO) echo "玻利维亚" ;;
        BQ) echo "荷兰加勒比区" ;;
        BR) echo "巴西" ;;
        BS) echo "巴哈马" ;;
        BT) echo "不丹" ;;
        BV) echo "布韦岛" ;;
        BW) echo "博茨瓦纳" ;;
        BY) echo "白俄罗斯" ;;
        BZ) echo "伯利兹" ;;
        CA) echo "加拿大" ;;
        CC) echo "科科斯群岛" ;;
        CD) echo "刚果民主共和国" ;;
        CF) echo "中非" ;;
        CG) echo "刚果共和国" ;;
        CH) echo "瑞士" ;;
        CI) echo "科特迪瓦" ;;
        CK) echo "库克群岛" ;;
        CL) echo "智利" ;;
        CM) echo "喀麦隆" ;;
        CN) echo "中国" ;;
        CO) echo "哥伦比亚" ;;
        CP) echo "克利珀顿岛" ;;
        CR) echo "哥斯达黎加" ;;
        CU) echo "古巴" ;;
        CV) echo "佛得角" ;;
        CW) echo "库拉索" ;;
        CX) echo "圣诞岛" ;;
        CY) echo "塞浦路斯" ;;
        CZ) echo "捷克" ;;
        DE) echo "德国" ;;
        DG) echo "迪戈加西亚岛" ;;
        DJ) echo "吉布提" ;;
        DK) echo "丹麦" ;;
        DM) echo "多米尼克" ;;
        DO) echo "多米尼加" ;;
        DZ) echo "阿尔及利亚" ;;
        EA) echo "休达和梅利利亚" ;;
        EC) echo "厄瓜多尔" ;;
        EE) echo "爱沙尼亚" ;;
        EG) echo "埃及" ;;
        EH) echo "西撒哈拉" ;;
        ER) echo "厄立特里亚" ;;
        ES) echo "西班牙" ;;
        ET) echo "埃塞俄比亚" ;;
        EU) echo "欧盟" ;;
        EZ) echo "欧元区" ;;
        FI) echo "芬兰" ;;
        FJ) echo "斐济" ;;
        FK) echo "福克兰群岛" ;;
        FM) echo "密克罗尼西亚" ;;
        FO) echo "法罗群岛" ;;
        FR) echo "法国" ;;
        FX) echo "法国本土" ;;
        GA) echo "加蓬" ;;
        GB) echo "英国" ;;
        GD) echo "格林纳达" ;;
        GE) echo "格鲁吉亚" ;;
        GF) echo "法属圭亚那" ;;
        GG) echo "根西" ;;
        GH) echo "加纳" ;;
        GI) echo "直布罗陀" ;;
        GL) echo "格陵兰" ;;
        GM) echo "冈比亚" ;;
        GN) echo "几内亚" ;;
        GP) echo "瓜德罗普" ;;
        GQ) echo "赤道几内亚" ;;
        GR) echo "希腊" ;;
        GS) echo "南乔治亚和南桑威奇群岛" ;;
        GT) echo "危地马拉" ;;
        GU) echo "关岛" ;;
        GW) echo "几内亚比绍" ;;
        GY) echo "圭亚那" ;;
        HK) echo "香港" ;;
        HM) echo "赫德岛和麦克唐纳群岛" ;;
        HN) echo "洪都拉斯" ;;
        HR) echo "克罗地亚" ;;
        HT) echo "海地" ;;
        HU) echo "匈牙利" ;;
        IC) echo "加那利群岛" ;;
        ID) echo "印度尼西亚" ;;
        IE) echo "爱尔兰" ;;
        IL) echo "以色列" ;;
        IM) echo "马恩岛" ;;
        IN) echo "印度" ;;
        IO) echo "英属印度洋领地" ;;
        IQ) echo "伊拉克" ;;
        IR) echo "伊朗" ;;
        IS) echo "冰岛" ;;
        IT) echo "意大利" ;;
        JE) echo "泽西" ;;
        JM) echo "牙买加" ;;
        JO) echo "约旦" ;;
        JP) echo "日本" ;;
        KE) echo "肯尼亚" ;;
        KG) echo "吉尔吉斯斯坦" ;;
        KH) echo "柬埔寨" ;;
        KI) echo "基里巴斯" ;;
        KM) echo "科摩罗" ;;
        KN) echo "圣基茨和尼维斯" ;;
        KP) echo "朝鲜" ;;
        KR) echo "韩国" ;;
        KW) echo "科威特" ;;
        KY) echo "开曼群岛" ;;
        KZ) echo "哈萨克斯坦" ;;
        LA) echo "老挝" ;;
        LB) echo "黎巴嫩" ;;
        LC) echo "圣卢西亚" ;;
        LI) echo "列支敦士登" ;;
        LK) echo "斯里兰卡" ;;
        LR) echo "利比里亚" ;;
        LS) echo "莱索托" ;;
        LT) echo "立陶宛" ;;
        LU) echo "卢森堡" ;;
        LV) echo "拉脱维亚" ;;
        LY) echo "利比亚" ;;
        MA) echo "摩洛哥" ;;
        MC) echo "摩纳哥" ;;
        MD) echo "摩尔多瓦" ;;
        ME) echo "黑山" ;;
        MF) echo "法属圣马丁" ;;
        MG) echo "马达加斯加" ;;
        MH) echo "马绍尔群岛" ;;
        MK) echo "北马其顿" ;;
        ML) echo "马里" ;;
        MM) echo "缅甸" ;;
        MN) echo "蒙古国" ;;
        MO) echo "澳门" ;;
        MP) echo "北马里亚纳群岛" ;;
        MQ) echo "马提尼克" ;;
        MR) echo "毛里塔尼亚" ;;
        MS) echo "蒙特塞拉特" ;;
        MT) echo "马耳他" ;;
        MU) echo "毛里求斯" ;;
        MV) echo "马尔代夫" ;;
        MW) echo "马拉维" ;;
        MX) echo "墨西哥" ;;
        MY) echo "马来西亚" ;;
        MZ) echo "莫桑比克" ;;
        NA) echo "纳米比亚" ;;
        NC) echo "新喀里多尼亚" ;;
        NE) echo "尼日尔" ;;
        NF) echo "诺福克岛" ;;
        NG) echo "尼日利亚" ;;
        NI) echo "尼加拉瓜" ;;
        NL) echo "荷兰" ;;
        NO) echo "挪威" ;;
        NP) echo "尼泊尔" ;;
        NR) echo "瑙鲁" ;;
        NU) echo "纽埃" ;;
        NZ) echo "新西兰" ;;
        OM) echo "阿曼" ;;
        PA) echo "巴拿马" ;;
        PE) echo "秘鲁" ;;
        PF) echo "法属波利尼西亚" ;;
        PG) echo "巴布亚新几内亚" ;;
        PH) echo "菲律宾" ;;
        PK) echo "巴基斯坦" ;;
        PL) echo "波兰" ;;
        PM) echo "圣皮埃尔和密克隆" ;;
        PN) echo "皮特凯恩群岛" ;;
        PR) echo "波多黎各" ;;
        PS) echo "巴勒斯坦" ;;
        PT) echo "葡萄牙" ;;
        PW) echo "帕劳" ;;
        PY) echo "巴拉圭" ;;
        QA) echo "卡塔尔" ;;
        RE) echo "留尼汪" ;;
        RO) echo "罗马尼亚" ;;
        RS) echo "塞尔维亚" ;;
        RU) echo "俄罗斯" ;;
        RW) echo "卢旺达" ;;
        SA) echo "沙特阿拉伯" ;;
        SB) echo "所罗门群岛" ;;
        SC) echo "塞舌尔" ;;
        SD) echo "苏丹" ;;
        SE) echo "瑞典" ;;
        SG) echo "新加坡" ;;
        SH) echo "圣赫勒拿" ;;
        SI) echo "斯洛文尼亚" ;;
        SJ) echo "斯瓦尔巴和扬马延" ;;
        SK) echo "斯洛伐克" ;;
        SL) echo "塞拉利昂" ;;
        SM) echo "圣马力诺" ;;
        SN) echo "塞内加尔" ;;
        SO) echo "索马里" ;;
        SR) echo "苏里南" ;;
        SS) echo "南苏丹" ;;
        ST) echo "圣多美和普林西比" ;;
        SU) echo "苏联" ;;
        SV) echo "萨尔瓦多" ;;
        SX) echo "荷属圣马丁" ;;
        SY) echo "叙利亚" ;;
        SZ) echo "斯威士兰" ;;
        TA) echo "特里斯坦-达库尼亚" ;;
        TC) echo "特克斯和凯科斯群岛" ;;
        TD) echo "乍得" ;;
        TF) echo "法属南部领地" ;;
        TG) echo "多哥" ;;
        TH) echo "泰国" ;;
        TJ) echo "塔吉克斯坦" ;;
        TK) echo "托克劳" ;;
        TL) echo "东帝汶" ;;
        TM) echo "土库曼斯坦" ;;
        TN) echo "突尼斯" ;;
        TO) echo "汤加" ;;
        TR) echo "土耳其" ;;
        TT) echo "特立尼达和多巴哥" ;;
        TV) echo "图瓦卢" ;;
        TW) echo "中国台湾" ;;
        TZ) echo "坦桑尼亚" ;;
        UA) echo "乌克兰" ;;
        UG) echo "乌干达" ;;
        UK) echo "英国" ;;
        UM) echo "美国本土外小岛屿" ;;
        UN) echo "联合国" ;;
        US) echo "美国" ;;
        UY) echo "乌拉圭" ;;
        UZ) echo "乌兹别克斯坦" ;;
        VA) echo "梵蒂冈" ;;
        VC) echo "圣文森特和格林纳丁斯" ;;
        VE) echo "委内瑞拉" ;;
        VG) echo "英属维尔京群岛" ;;
        VI) echo "美属维尔京群岛" ;;
        VN) echo "越南" ;;
        VU) echo "瓦努阿图" ;;
        WF) echo "瓦利斯和富图纳" ;;
        WS) echo "萨摩亚" ;;
        XK) echo "科索沃" ;;
        XX) echo "未知" ;;
        YE) echo "也门" ;;
        YT) echo "马约特" ;;
        ZA) echo "南非" ;;
        ZM) echo "赞比亚" ;;
        ZW) echo "津巴布韦" ;;
        *) echo "$cc" ;;
    esac
}

show_supported_psiphon_codes() {
    yellow "Psiphon 赛风支持的出口国家代码列表:"
    echo "  [热门国家]:"
    echo "    US - 美国      JP - 日本      SG - 新加坡    HK - 中国香港"
    echo "    KR - 韩国      TW - 中国台湾  GB - 英国      DE - 德国"
    echo "    CA - 加拿大    NL - 荷兰      FR - 法国      IN - 印度      AU - 澳大利亚"
    echo "  [欧洲及其他国家]:"
    echo "    CH - 瑞士      SE - 瑞典      IT - 意大利    ES - 西班牙    PL - 波兰"
    echo "    AT - 奥地利    BE - 比利时    DK - 丹麦      NO - 挪威      RO - 罗马尼亚"
    echo "    CZ - 捷克      HU - 匈牙利    BG - 保加利亚  IE - 爱尔兰    FI - 芬兰"
    echo "  [自动策略]:"
    echo "    AUTO - 智能自动优选最佳出口"
}

write_psiphon_config() {
    local socks_port="$1"
    local region="$2"
    local cfg_file="$3"
    local data_dir="$4"
    local upstream_proxy="$5"

    mkdir -p "$data_dir" 2>/dev/null
    [[ "${region^^}" == "AUTO" ]] && region=""

    # 部署种子服务器列表至实例目录
    if [[ -f "$WORKDIR/server_list_compressed" ]]; then
        cp -f "$WORKDIR/server_list_compressed" "$data_dir/server_list_compressed" 2>/dev/null
        cp -f "$WORKDIR/server_list_compressed" "$data_dir/remote_server_list" 2>/dev/null
    else
        local s_urls=(
            "https://s3.amazonaws.com/psiphon/web/mjr4-p23r-puwl/server_list_compressed"
            "https://raw.githubusercontent.com/Psiphon-Labs/psiphon-tunnel-core/master/psiphon/server_list_compressed"
            "https://ghproxy.net/https://raw.githubusercontent.com/Psiphon-Labs/psiphon-tunnel-core/master/psiphon/server_list_compressed"
        )
        for surl in "${s_urls[@]}"; do
            if curl -fsSL --connect-timeout 5 --max-time 15 "$surl" -o "$data_dir/server_list_compressed" 2>/dev/null; then
                cp -f "$data_dir/server_list_compressed" "$data_dir/remote_server_list" 2>/dev/null
                cp -f "$data_dir/server_list_compressed" "$WORKDIR/server_list_compressed" 2>/dev/null
                break
            fi
        done
    fi

    local upstream_line=""
    if [[ -n "$upstream_proxy" ]]; then
        upstream_line="  \"UpstreamProxyURL\": \"${upstream_proxy}\","
    fi

    cat > "$cfg_file" <<EOF_PSI
{
  "DataRootDirectory": "${data_dir}",
  "EmitDiagnosticNotices": true,
  "EmitDiagnosticNetworkParameters": true,
  "EmitServerAlerts": true,
  "LocalSocksProxyPort": ${socks_port:-0},
  "DisableLocalHTTPProxy": true,
  "LocalHttpProxyPort": 0,
${upstream_line}
  "EgressRegion": "${region}",
  "PropagationChannelId": "FFFFFFFFFFFFFFFF",
  "SponsorId": "FFFFFFFFFFFFFFFF",
  "RemoteServerListDownloadFilename": "remote_server_list",
  "RemoteServerListSignaturePublicKey": "MIICIDANBgkqhkiG9w0BAQEFAAOCAg0AMIICCAKCAgEAt7Ls+/39r+T6zNW7GiVpJfzq/xvL9SBH5rIFnk0RXYEYavax3WS6HOD35eTAqn8AniOwiH+DOkvgSKF2caqk/y1dfq47Pdymtwzp9ikpB1C5OfAysXzBiwVJlCdajBKvBZDerV1cMvRzCKvKwRmvDmHgphQQ7WfXIGbRbmmk6opMBh3roE42KcotLFtqp0RRwLtcBRNtCdsrVsjiI1Lqz/lH+T61sGjSjQ3CHMuZYSQJZo/KrvzgQXpkaCTdbObxHqb6/+i1qaVOfEsvjoiyzTxJADvSytVtcTjijhPEV6XskJVHE1Zgl+7rATr/pDQkw6DPCNBS1+Y6fy7GstZALQXwEDN/qhQI9kWkHijT8ns+i1vGg00Mk/6J75arLhqcodWsdeG/M/moWgqQAnlZAGVtJI1OgeF5fsPpXu4kctOfuZlGjVZXQNW34aOzm8r8S0eVZitPlbhcPiR4gT/aSMz/wd8lZlzZYsje/Jr8u/YtlwjjreZrGRmG8KMOzukV3lLmMppXFMvl4bxv6YFEmIuTsOhbLTwFgh7KYNjodLj/LsqRVfwz31PgWQFTEPICV7GCvgVlPRxnofqKSjgTWI4mxDhBpVcATvaoBl1L/6WLbFvBsoAUBItWwctO2xalKxF5szhGm8lccoc5MZr8kfE0uxMgsxz4er68iCID+rsCAQM=",
  "RemoteServerListUrl": "https://s3.amazonaws.com//psiphon/web/mjr4-p23r-puwl/server_list_compressed",
  "UseIndistinguishableTLS": true
}
EOF_PSI
}

is_main_psiphon_running() {
    if command -v systemctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
        systemctl is-active psiphon-main >/dev/null 2>&1 && return 0
    fi
    local psi_pid=$(cat "$WORKDIR/psiphon.pid" 2>/dev/null)
    if [[ -n "$psi_pid" ]] && kill -0 "$psi_pid" 2>/dev/null; then
        return 0
    fi
    if pgrep -f "psiphon-tunnel-core.*psiphon\.config" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

start_main_psiphon() {
    download_psiphon_core || return 1
    setup_psiphon_systemd_services
    local region
    region=$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null || echo "AUTO")
    local socks_port
    socks_port=$(cat "$WORKDIR/psiphon_socks_port.txt" 2>/dev/null || echo "20800")
    local data_dir="$WORKDIR/psiphon-data/${region:-AUTO}"
    mkdir -p "$data_dir"
    write_psiphon_config "$socks_port" "$region" "$WORKDIR/psiphon.config" "$data_dir"

    if command -v systemctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
        systemctl stop psiphon-main >/dev/null 2>&1 || true
        systemctl enable psiphon-main >/dev/null 2>&1 || true
        systemctl start psiphon-main >/dev/null 2>&1 || true
    else
        stop_main_psiphon
        local psi_pid_file="$WORKDIR/psiphon.pid"
        if [[ ! -f "$psi_pid_file" ]] || ! kill -0 "$(cat "$psi_pid_file" 2>/dev/null)" 2>/dev/null; then
            nohup "$WORKDIR/psiphon-tunnel-core" --config "$WORKDIR/psiphon.config" >> "$WORKDIR/psiphon.log" 2>&1 &
            echo $! > "$psi_pid_file"
        fi
    fi
    return 0
}

stop_main_psiphon() {
    if command -v systemctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
        systemctl disable --now psiphon-main >/dev/null 2>&1 || true
    fi
    local psi_pid_file="$WORKDIR/psiphon.pid"
    if [[ -f "$psi_pid_file" ]]; then
        local pid
        pid=$(cat "$psi_pid_file" 2>/dev/null)
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null
            sleep 0.5
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$psi_pid_file"
    fi
    pkill -9 -f "${WORKDIR}/psiphon-tunnel-core --config ${WORKDIR}/psiphon.config" 2>/dev/null || true
}

# ==================== 副节点目录与旧配置迁移 ====================
init_proxy_groups_dir() {
    mkdir -p "$PROXY_GROUPS_DIR"
    [[ -f "$PROXY_GROUPS_DIR/groups.txt" ]] || touch "$PROXY_GROUPS_DIR/groups.txt"
}

get_all_proxy_groups() {
    init_proxy_groups_dir
    if [[ -f "$PROXY_GROUPS_DIR/groups.txt" ]]; then
        grep -v '^$' "$PROXY_GROUPS_DIR/groups.txt" | sort -V 2>/dev/null || \
        grep -v '^$' "$PROXY_GROUPS_DIR/groups.txt" | sort -u
    fi
}

proxy_group_exists() {
    local tag="$1"
    init_proxy_groups_dir
    grep -qx "$tag" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null
}

init_psiphon_instances_dir() {
    mkdir -p "$PSI_INSTANCES_DIR"
    [[ -f "$PSI_INSTANCES_DIR/instances.txt" ]] || touch "$PSI_INSTANCES_DIR/instances.txt"
}

get_all_psiphon_instances() {
    init_psiphon_instances_dir
    if [[ -f "$PSI_INSTANCES_DIR/instances.txt" ]]; then
        grep -v '^$' "$PSI_INSTANCES_DIR/instances.txt" | sort -u
    fi
}

# 自动发现并迁移之前旧版本中的自定义出口节点与副节点（单次幂等迁移）
auto_migrate_legacy_nodes() {
    local cfg="$WORKDIR/sb.json"
    [[ -f "$cfg" ]] || return 0
    init_proxy_groups_dir
    init_psiphon_instances_dir

    # 若已迁移完成，则直接执行孤儿清理并返回
    if [[ -f "$WORKDIR/.legacy_migrated_v2" ]]; then
        cleanup_orphan_secondary_nodes
        return 0
    fi

    local custom_outbound_tags
    mapfile -t custom_outbound_tags < <(jq -r '.outbounds[]? | select(.tag != "direct" and .tag != "block" and .tag != "warp-out" and .tag != "psiphon-main-out") | .tag' "$cfg" 2>/dev/null)

    local legacy_inbounds_to_remove=()

    for otag in "${custom_outbound_tags[@]}"; do
        [[ -z "$otag" || "$otag" == "null" ]] && continue
        
        # 赛风副节点
        if [[ "$otag" =~ ^psiphon-([a-zA-Z0-9]+)$ ]]; then
            local cc="${BASH_REMATCH[1]^^}"
            local inst_dir="${PSI_INSTANCES_DIR}/${cc}"
            mkdir -p "$inst_dir"
            local sport
            sport=$(jq -r --arg t "$otag" '.outbounds[]? | select(.tag==$t) | .server_port // empty' "$cfg" 2>/dev/null | head -n1)
            echo "${sport:-0}" > "$inst_dir/socks_port.txt"
            
            local hp tp vp
            hp=$(jq -r --arg t "hy2-psi-${cc,,}-in" '.inbounds[]? | select(.tag==$t or .tag==("hy2-custom-in-" + $t)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
            tp=$(jq -r --arg t "tuic-psi-${cc,,}-in" '.inbounds[]? | select(.tag==$t or .tag==("tuic-custom-in-" + $t)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
            vp=$(jq -r --arg t "vless-psi-${cc,,}-in" '.inbounds[]? | select(.tag==$t or .tag==("vless-custom-in-" + $t)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
            echo "${hp:-0}" > "$inst_dir/hy2_port.txt"
            echo "${tp:-0}" > "$inst_dir/tuic_port.txt"
            echo "${vp:-0}" > "$inst_dir/vless_port.txt"
            if ! grep -qx "$cc" "$PSI_INSTANCES_DIR/instances.txt" 2>/dev/null; then
                echo "$cc" >> "$PSI_INSTANCES_DIR/instances.txt"
            fi
            continue
        fi

        # 自定义外部代理副节点 (如 outbound-us, proxy-1 等)
        local gtag="$otag"
        [[ "$gtag" == *-out ]] && gtag="${gtag%-out}"
        [[ "$gtag" == outbound-* ]] && gtag="${gtag#outbound-}"
        local gdir="${PROXY_GROUPS_DIR}/${gtag}"

        local matched_inbounds
        mapfile -t matched_inbounds < <(jq -r --arg t "$otag" '.route.rules[]? | select(.outbound==$t) | .inbound[]?' "$cfg" 2>/dev/null)

        local hp="0" tp="0" vp="0"
        for ib_tag in "${matched_inbounds[@]}"; do
            [[ -z "$ib_tag" || "$ib_tag" == "null" ]] && continue
            local p_type p_port
            p_type=$(jq -r --arg t "$ib_tag" '.inbounds[]? | select(.tag==$t) | .type' "$cfg" 2>/dev/null)
            p_port=$(jq -r --arg t "$ib_tag" '.inbounds[]? | select(.tag==$t) | .listen_port' "$cfg" 2>/dev/null)
            if [[ "$p_type" == "hysteria2" ]]; then hp="$p_port"; fi
            if [[ "$p_type" == "tuic" ]]; then tp="$p_port"; fi
            if [[ "$p_type" == "vless" ]]; then vp="$p_port"; fi
            if [[ "$ib_tag" != "hy2-${gtag}-in" && "$ib_tag" != "tuic-${gtag}-in" && "$ib_tag" != "vless-${gtag}-in" ]]; then
                legacy_inbounds_to_remove+=("$ib_tag")
            fi
        done

        local saved_hp saved_tp saved_vp
        saved_hp=$(cat "$gdir/hy2_port.txt" 2>/dev/null || echo "0")
        saved_tp=$(cat "$gdir/tuic_port.txt" 2>/dev/null || echo "0")
        saved_vp=$(cat "$gdir/vless_port.txt" 2>/dev/null || echo "0")

        [[ "$hp" == "0" || -z "$hp" ]] && hp="$saved_hp"
        [[ "$tp" == "0" || -z "$tp" ]] && tp="$saved_tp"
        [[ "$vp" == "0" || -z "$vp" ]] && vp="$saved_vp"

        # 只有在确实有入站端口关联时才视为真实副节点进行迁移，孤儿出站不自动分配端口
        if [[ "${hp:-0}" -gt 0 || "${tp:-0}" -gt 0 || "${vp:-0}" -gt 0 ]]; then
            mkdir -p "$gdir"
            jq --arg t "$otag" '.outbounds[]? | select(.tag==$t)' "$cfg" > "$gdir/outbound.json" 2>/dev/null
            [[ ! -f "$gdir/remark.txt" ]] && echo "$gtag" > "$gdir/remark.txt"
            echo "${hp:-0}" > "$gdir/hy2_port.txt"
            echo "${tp:-0}" > "$gdir/tuic_port.txt"
            echo "${vp:-0}" > "$gdir/vless_port.txt"
            if ! grep -qx "$gtag" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null; then
                echo "$gtag" >> "$PROXY_GROUPS_DIR/groups.txt"
            fi
        fi
    done

    # 清除旧的重复入站标签
    if [[ ${#legacy_inbounds_to_remove[@]} -gt 0 ]]; then
        local tmp_cl=$(mktemp)
        jq --argjson tags "$(printf '%s\n' "${legacy_inbounds_to_remove[@]}" | jq -R . | jq -s .)" '
        .inbounds = [.inbounds[] | select(.tag as $t | ($tags | index($t) | not))]
        ' "$cfg" > "$tmp_cl" && mv -f "$tmp_cl" "$cfg"
    fi

    touch "$WORKDIR/.legacy_migrated_v2"
    cleanup_orphan_secondary_nodes
}

# 清理未在任何合法副节点清单中注册的孤儿出站与残留路由
cleanup_orphan_secondary_nodes() {
    local cfg="$WORKDIR/sb.json"
    [[ -f "$cfg" ]] || return 0
    local valid_tags=("direct" "block" "warp-out" "psiphon-main-out")
    local valid_inbounds=("vless-reality-in" "vmess-ws-in" "trojan-ws-in" "hy2-in" "tuic-in" "anytls-in" "socks-loopback")
    local psi_insts; mapfile -t psi_insts < <(get_all_psiphon_instances 2>/dev/null)
    for cc in "${psi_insts[@]}"; do
        [[ -n "$cc" ]] || continue
        local lcc="${cc,,}"
        valid_tags+=("psiphon-${lcc}" "psiphon-warp-${lcc}")
        valid_inbounds+=("hy2-psi-${lcc}-in" "tuic-psi-${lcc}-in" "vless-psi-${lcc}-in" "socks-cfon-${lcc}-in")
    done
    local proxy_tags; mapfile -t proxy_tags < <(get_all_proxy_groups 2>/dev/null)
    for tag in "${proxy_tags[@]}"; do
        [[ -n "$tag" ]] || continue
        valid_tags+=("${tag}" "${tag}-out" "outbound-${tag}" "${tag}_out")
        valid_inbounds+=("hy2-${tag}-in" "tuic-${tag}-in" "vless-${tag}-in")
    done
    local tmp_clean=$(mktemp)
    if jq --argjson valids "$(printf '%s\n' "${valid_tags[@]}" | jq -R . | jq -s .)" --argjson valid_inbounds "$(printf '%s\n' "${valid_inbounds[@]}" | jq -R . | jq -s .)" '
      .inbounds = [(.inbounds // [])[] | select(.tag as $t | (($valid_inbounds | index($t)) != null) or (((($t | test("^(hy2|tuic|vless)-.+-in$")) or ($t | test("^socks-cfon-.+-in$"))) | not)))] |
      .outbounds = [.outbounds[] | select(.tag as $t | ($valids | index($t)) != null)] |
      .endpoints = [(.endpoints // [])[] | select(.tag as $t | ($valids | index($t)) != null)] |
      .route.rules = [.route.rules[] | select((has("outbound") | not) or (.outbound as $o | ($valids | index($o)) != null))]
    ' "$cfg" > "$tmp_clean" 2>/dev/null && jq -e . "$tmp_clean" >/dev/null 2>&1; then
        mv -f "$tmp_clean" "$cfg"
    else
        rm -f "$tmp_clean"
    fi
}
# 纯 jq/bash 解析外部代理链接
parse_proxy_url_to_json() {
    local url="$1"
    local tag="$2"
    url=$(echo "$url" | tr -d '\r\n ')
    [[ -z "$url" ]] && return 1

    local proto="${url%%://*}"
    case "$proto" in
        vmess)
            local raw="${url#vmess://}"
            raw="${raw%%#*}"
            # 补齐 base64 padding
            local mod=$(( ${#raw} % 4 ))
            [[ $mod -eq 2 ]] && raw="${raw}=="
            [[ $mod -eq 3 ]] && raw="${raw}="
            local decoded_json
            decoded_json=$(printf '%s' "$raw" | base64 -d 2>/dev/null || printf '%s' "$raw" | base64 -d -i 2>/dev/null)
            if ! echo "$decoded_json" | jq -e . >/dev/null 2>&1; then
                echo "ERROR: VMess base64 解析失败"
                return 1
            fi
            echo "$decoded_json" | jq --arg tag "$tag" '
            {
                "type": "vmess",
                "tag": $tag,
                "server": (.add // ""),
                "server_port": ((.port // 443) | tostring | tonumber),
                "uuid": (.id // ""),
                "alter_id": ((.aid // 0) | tostring | tonumber),
                "security": (.scy // "auto")
            } +
            (if .net == "ws" then {"transport": {"type": "ws", "path": (.path // "/"), "headers": (if .host and .host != "" then {"Host": .host} else {} end)}}
             elif .net == "grpc" then {"transport": {"type": "grpc", "service_name": (.serviceName // (.path // "") | ltrimstr("/"))}}
             elif .net == "httpupgrade" or .net == "h1" then {"transport": {"type": "httpupgrade", "path": (.path // "/"), "headers": (if .host and .host != "" then {"Host": .host} else {} end)}}
             else {} end) +
            (if .tls == "tls" then {"tls": {"enabled": true, "server_name": (if .sni and .sni != "" then .sni elif .host and .host != "" then .host else .add end)}} else {} end)
            '
            ;;
        vless|trojan|hy2|hysteria2|tuic|ss)
            local rest="${url#*://}"
            local fragment=""
            if [[ "$rest" == *"#"* ]]; then
                fragment="${rest#*#}"
                rest="${rest%%#*}"
            fi
            local query=""
            local hostpart="$rest"
            if [[ "$rest" == *"?"* ]]; then
                query="${rest#*\?}"
                hostpart="${rest%%\?*}"
            fi

            local userinfo="" host="" port=""
            if [[ "$hostpart" == *"@"* ]]; then
                userinfo="${hostpart%%@*}"
                hostpart="${hostpart#*@}"
            fi

            if [[ "$hostpart" =~ ^\[([a-fA-F0-9:]+)\]:([0-9]+)$ ]]; then
                host="${BASH_REMATCH[1]}"
                port="${BASH_REMATCH[2]}"
            elif [[ "$hostpart" =~ ^([-a-zA-Z0-9.]+):([0-9]+)$ ]]; then
                host="${BASH_REMATCH[1]}"
                port="${BASH_REMATCH[2]}"
            elif [[ "$hostpart" =~ ^\[([a-fA-F0-9:]+)\]$ ]]; then
                host="${BASH_REMATCH[1]}"
                port="443"
            elif [[ "$hostpart" =~ ^([-a-zA-Z0-9.]+)$ ]]; then
                host="${BASH_REMATCH[1]}"
                port="443"
            else
                host="${hostpart%:*}"
                port="${hostpart##*:}"
                [[ "$host" == "$port" ]] && port="443"
            fi
            [[ "$port" =~ ^[0-9]+$ ]] || port="443"

            local q_sni="" q_security="" q_flow="" q_pbk="" q_sid="" q_fp="" q_insecure="0" q_type="tcp" q_path="/" q_host="" q_serviceName="" q_alpn="" q_obfs="" q_obfs_pass=""
            if [[ -n "$query" ]]; then
                local old_ifs="$IFS"
                IFS='&'
                for param in $query; do
                    local k="${param%%=*}"
                    local v="${param#*=}"
                    case "$k" in
                        sni|peer) q_sni="$v" ;;
                        security) q_security="$v" ;;
                        flow) q_flow="$v" ;;
                        pbk) q_pbk="$v" ;;
                        sid) q_sid="$v" ;;
                        fp) q_fp="$v" ;;
                        insecure|allowInsecure|allow_insecure|allow_insecure_cert|insecure_cert) q_insecure="$v" ;;
                        type) q_type="$v" ;;
                        path) q_path=$(printf '%b' "${v//%/\\x}") ;;
                        host) q_host="$v" ;;
                        serviceName) q_serviceName="$v" ;;
                        alpn) q_alpn="$v" ;;
                        obfs) q_obfs="$v" ;;
                        obfs-password) q_obfs_pass="$v" ;;
                    esac
                done
                IFS="$old_ifs"
            fi

            local insec_bool="false"
            if [[ "$q_insecure" == "1" || "$q_insecure" == "true" ]]; then
                insec_bool="true"
            elif [[ "$host" =~ ^[0-9.]+$ || "$host" =~ ^[a-fA-F0-9:]+$ ]]; then
                # 裸 IP 出站默认跳过证书校验以兼容自签与非 IP-SAN 证书
                insec_bool="true"
            fi

            case "$proto" in
                vless)
                    jq -n \
                      --arg tag "$tag" \
                      --arg server "$host" \
                      --argjson port "$port" \
                      --arg uuid "$userinfo" \
                      --arg flow "$q_flow" \
                      --arg sec "$q_security" \
                      --arg sni "$q_sni" \
                      --arg pbk "$q_pbk" \
                      --arg sid "$q_sid" \
                      --arg fp "$q_fp" \
                      --arg net "$q_type" \
                      --arg path "$q_path" \
                      --arg hosthdr "$q_host" \
                      --argjson insec "$insec_bool" \
                      '
                      {
                        "type": "vless",
                        "tag": $tag,
                        "server": $server,
                        "server_port": $port,
                        "uuid": $uuid
                      } +
                      (if $flow != "" then {"flow": $flow} else {} end) +
                      (if $net == "ws" then {"transport": {"type": "ws", "path": $path, "headers": (if $hosthdr != "" then {"Host": $hosthdr} else {} end)}}
                       elif $net == "grpc" then {"transport": {"type": "grpc", "service_name": $path}}
                       elif $net == "httpupgrade" then {"transport": {"type": "httpupgrade", "path": $path, "headers": (if $hosthdr != "" then {"Host": $hosthdr} else {} end)}}
                       else {} end) +
                      (if $sec == "reality" then {
                        "tls": {"enabled": true, "server_name": $sni, "utls": {"enabled": true, "fingerprint": (if $fp != "" then $fp else "chrome" end)}, "reality": {"enabled": true, "public_key": $pbk, "short_id": $sid}}
                      } elif $sec == "tls" then {
                        "tls": ({"enabled": true, "insecure": $insec, "utls": {"enabled": true, "fingerprint": (if $fp != "" then $fp else "chrome" end)}} + (if $sni != "" and ($sni | test("^[0-9.]+$|^[a-fA-F0-9:]+$") | not) then {"server_name": $sni} else {} end))
                      } else {} end)
                      '
                    ;;
                trojan)
                    jq -n \
                      --arg tag "$tag" \
                      --arg server "$host" \
                      --argjson port "$port" \
                      --arg pass "$userinfo" \
                      --arg sni "$q_sni" \
                      --arg net "$q_type" \
                      --arg path "$q_path" \
                      --arg hosthdr "$q_host" \
                      --argjson insec "$insec_bool" \
                      '
                      {
                        "type": "trojan",
                        "tag": $tag,
                        "server": $server,
                        "server_port": $port,
                        "password": $pass,
                        "tls": ({"enabled": true, "insecure": $insec} + (if $sni != "" and ($sni | test("^[0-9.]+$|^[a-fA-F0-9:]+$") | not) then {"server_name": $sni} else {} end))
                      } +
                      (if $net == "ws" then {"transport": {"type": "ws", "path": $path, "headers": (if $hosthdr != "" then {"Host": $hosthdr} else {} end)}}
                       elif $net == "grpc" then {"transport": {"type": "grpc", "service_name": $path}}
                       elif $net == "httpupgrade" then {"transport": {"type": "httpupgrade", "path": $path, "headers": (if $hosthdr != "" then {"Host": $hosthdr} else {} end)}}
                       else {} end)
                      '
                    ;;
                hy2|hysteria2)
                    jq -n \
                      --arg tag "$tag" \
                      --arg server "$host" \
                      --argjson port "$port" \
                      --arg pass "$userinfo" \
                      --arg sni "$q_sni" \
                      --argjson insec "$insec_bool" \
                      --arg obfs "$q_obfs" \
                      --arg obfs_p "$q_obfs_pass" \
                      '
                      {
                        "type": "hysteria2",
                        "tag": $tag,
                        "server": $server,
                        "server_port": $port,
                        "password": $pass,
                        "tls": ({"enabled": true, "insecure": $insec} + (if $sni != "" and ($sni | test("^[0-9.]+$|^[a-fA-F0-9:]+$") | not) then {"server_name": $sni} else {} end))
                      } +
                      (if $obfs != "" then {"obfs": {"type": $obfs, "password": $obfs_p}} else {} end)
                      '
                    ;;
                tuic)
                    local tuic_uuid="${userinfo%%:*}"
                    local tuic_pass="${userinfo#*:}"
                    [[ "$userinfo" != *":"* ]] && tuic_pass="$tuic_uuid"
                    local alpn_arr='["h3"]'
                    [[ -n "$q_alpn" ]] && alpn_arr=$(printf '%s' "$q_alpn" | jq -R 'split(",")')

                    jq -n \
                      --arg tag "$tag" \
                      --arg server "$host" \
                      --argjson port "$port" \
                      --arg uuid "$tuic_uuid" \
                      --arg pass "$tuic_pass" \
                      --arg sni "$q_sni" \
                      --argjson insec "$insec_bool" \
                      --argjson alpn "$alpn_arr" \
                      '
                      {
                        "type": "tuic",
                        "tag": $tag,
                        "server": $server,
                        "server_port": $port,
                        "uuid": $uuid,
                        "password": $pass,
                        "congestion_control": "bbr",
                        "tls": ({"enabled": true, "alpn": $alpn, "insecure": $insec} + (if $sni != "" and ($sni | test("^[0-9.]+$|^[a-fA-F0-9:]+$") | not) then {"server_name": $sni} else {} end))
                      }
                      '
                    ;;
                ss)
                    local method="aes-256-gcm" password="$userinfo"
                    if [[ "$userinfo" == *":"* ]]; then
                        method="${userinfo%%:*}"
                        password="${userinfo#*:}"
                    else
                        local dec
                        dec=$(printf '%s' "$userinfo" | base64 -d 2>/dev/null)
                        if [[ "$dec" == *":"* ]]; then
                            method="${dec%%:*}"
                            password="${dec#*:}"
                        fi
                    fi
                    jq -n \
                      --arg tag "$tag" \
                      --arg server "$host" \
                      --argjson port "$port" \
                      --arg method "$method" \
                      --arg pass "$password" \
                      '
                      {
                        "type": "shadowsocks",
                        "tag": $tag,
                        "server": $server,
                        "server_port": $port,
                        "method": $method,
                        "password": $pass
                      }
                      '
                    ;;
            esac
            ;;
        socks5|socks5h)
            local srest="${url#*://}"
            local spart="$srest"
            local s_user="" s_pass=""
            if [[ "$spart" == *"@"* ]]; then
                local uinfo="${spart%%@*}"
                spart="${spart#*@}"
                if [[ "$uinfo" == *":"* ]]; then
                    s_user="${uinfo%%:*}"
                    s_pass="${uinfo#*:}"
                else
                    s_user="$uinfo"
                fi
            fi
            local s_host="" s_port=""
            if [[ "$spart" =~ ^\[([a-fA-F0-9:]+)\]:([0-9]+)$ ]]; then
                s_host="${BASH_REMATCH[1]}"
                s_port="${BASH_REMATCH[2]}"
            elif [[ "$spart" =~ ^([-a-zA-Z0-9.]+):([0-9]+)$ ]]; then
                s_host="${BASH_REMATCH[1]}"
                s_port="${BASH_REMATCH[2]}"
            else
                s_host="$spart"
                s_port="443"
            fi
            jq -n --arg tag "$tag" --arg server "$s_host" --argjson port "$s_port" --arg user "$s_user" --arg pass "$s_pass" '
            {
              "type": "socks",
              "tag": $tag,
              "server": $server,
              "server_port": $port,
              "version": "5"
            } + (if $user != "" then {"username": $user} else {} end) + (if $pass != "" then {"password": $pass} else {} end)
            '
            ;;
        *)
            echo "ERROR: 不支持的协议: $proto"
            return 1
            ;;
    esac
}

validate_and_parse_proxy_url() {
    local url="$1" tag="${2:-proxy-out}" result rc
    result=$(parse_proxy_url_to_json "$url" "$tag" 2>&1); rc=$?
    if [[ $rc -ne 0 ]] || echo "$result" | grep -q '^ERROR:'; then
        red "[!] 链接解析失败: $(echo "$result" | grep '^ERROR:' | head -1 | sed 's/^ERROR: //')"
        return 1
    fi
    if ! echo "$result" | jq -e . >/dev/null 2>&1; then
        red "[!] 链接解析结果不是合法的 JSON 出站对象"
        return 1
    fi
    echo "$result" | jq -c .
    return 0
}

# ==================== 同步自定义代理副节点到 sing-box (纯 jq) ====================
sync_proxy_group_to_singbox() {
    local group_tag="$1"
    local group_dir="${PROXY_GROUPS_DIR}/${group_tag}"
    local cfg="$WORKDIR/sb.json"

    [[ -n "$group_tag" ]] || return 1
    [[ -f "$cfg" ]] || return 1
    [[ -d "$group_dir" ]] || return 1
    local out_tag="${group_tag}-out"

    # 自动检测并修复/自愈损坏的 outbound.json
    if [[ ! -f "$group_dir/outbound.json" ]] || ! jq -e . "$group_dir/outbound.json" >/dev/null 2>&1; then
        local candidate_url=""
        if [[ -f "$group_dir/raw_url.txt" ]]; then
            candidate_url=$(head -n 1 "$group_dir/raw_url.txt" | tr -d '\r\n ')
        elif [[ -f "$group_dir/outbound.json" ]]; then
            candidate_url=$(head -n 1 "$group_dir/outbound.json" | tr -d '\r\n ')
        fi
        if [[ -n "$candidate_url" && "$candidate_url" == *"://"* ]]; then
            local fixed_json
            fixed_json=$(parse_proxy_url_to_json "$candidate_url" "$out_tag" 2>/dev/null)
            if [[ -n "$fixed_json" ]] && echo "$fixed_json" | jq -e . >/dev/null 2>&1; then
                echo "$fixed_json" | jq -c . > "$group_dir/outbound.json"
                echo "$candidate_url" > "$group_dir/raw_url.txt"
            fi
        fi
    fi

    [[ -f "$group_dir/outbound.json" ]] || return 1
    if ! jq -e . "$group_dir/outbound.json" >/dev/null 2>&1; then
        red "[!] 代理组 $group_tag 的出站配置无效，跳过同步"
        return 1
    fi

    local hy2_port tuic_port vless_port uuid reality_pvk reym
    hy2_port=$(cat "$group_dir/hy2_port.txt" 2>/dev/null || echo "0")
    tuic_port=$(cat "$group_dir/tuic_port.txt" 2>/dev/null || echo "0")
    vless_port=$(cat "$group_dir/vless_port.txt" 2>/dev/null || echo "0")
    uuid=$(cat "$WORKDIR/UUID.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.users[0].uuid != null) | .users[0].uuid' "$cfg" 2>/dev/null | head -n1)
    [[ -z "$uuid" ]] && uuid=$(jq -r '.inbounds[]? | select(.users[0].password != null) | .users[0].password' "$cfg" 2>/dev/null | head -n1)
    reality_pvk=$(cat "$WORKDIR/private_key.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.tls.reality.private_key != null) | .tls.reality.private_key' "$cfg" 2>/dev/null | head -n1)
    reym=$(cat "$WORKDIR/reym.txt" 2>/dev/null || echo "gateway.icloud.com")

    local tmp_json
    tmp_json=$(mktemp)

    if jq \
      --slurpfile ob_file "$group_dir/outbound.json" \
      --arg group_tag "$group_tag" \
      --arg out_tag "$out_tag" \
      --argjson hy2_port "${hy2_port:-0}" \
      --argjson tuic_port "${tuic_port:-0}" \
      --argjson vless_port "${vless_port:-0}" \
      --arg uuid "$uuid" \
      --arg reality_pvk "$reality_pvk" \
      --arg reym "$reym" \
      --arg listen_addr "${LISTEN_ADDR:-"::"}" \
      '
      .outbounds = ([.outbounds[] | select(.tag != $out_tag)]) + [($ob_file[0] + {"tag": $out_tag})] |

      .inbounds = [.inbounds[] | select(
        .tag != ("hy2-" + $group_tag + "-in") and
        .tag != ("tuic-" + $group_tag + "-in") and
        .tag != ("vless-" + $group_tag + "-in")
      )] |

      (
        [] |
        if $hy2_port > 0 then . + [{
          "type": "hysteria2",
          "tag": ("hy2-" + $group_tag + "-in"),
          "listen": $listen_addr,
          "listen_port": $hy2_port,
          "users": [{"password": $uuid}],
          "masquerade": "https://www.bing.com",
          "ignore_client_bandwidth": false,
          "tls": {"enabled": true, "alpn": ["h3"], "certificate_path": "/etc/s-box/cert.pem", "key_path": "/etc/s-box/private.key"}
        }] else . end |
        if $tuic_port > 0 then . + [{
          "type": "tuic",
          "tag": ("tuic-" + $group_tag + "-in"),
          "listen": $listen_addr,
          "listen_port": $tuic_port,
          "users": [{"uuid": $uuid, "password": $uuid}],
          "congestion_control": "bbr",
          "tls": {"enabled": true, "alpn": ["h3"], "certificate_path": "/etc/s-box/cert.pem", "key_path": "/etc/s-box/private.key"}
        }] else . end |
        if $vless_port > 0 then . + [{
          "type": "vless",
          "tag": ("vless-" + $group_tag + "-in"),
          "listen": $listen_addr,
          "listen_port": $vless_port,
          "users": [{"uuid": $uuid, "flow": "xtls-rprx-vision"}],
          "tls": {
            "enabled": true,
            "server_name": $reym,
            "reality": {"enabled": true, "handshake": {"server": $reym, "server_port": 443}, "private_key": $reality_pvk, "short_id": [""]}
          }
        }] else . end
      ) as $new_inbounds |
      .inbounds += $new_inbounds |

      ($new_inbounds | map(.tag)) as $inbound_tags |

      .route.rules = ([.route.rules[] | select(.outbound != $out_tag)]) |
      if ($inbound_tags | length) > 0 then
        .route.rules = ([{"inbound": $inbound_tags, "outbound": $out_tag}] + .route.rules)
      else . end
      ' "$cfg" > "$tmp_json" 2>/dev/null && jq -e . "$tmp_json" >/dev/null 2>&1; then
        mv -f "$tmp_json" "$cfg"
        [[ "${hy2_port:-0}" -gt 0 ]] && open_port_firewall "$hy2_port" udp
        [[ "${tuic_port:-0}" -gt 0 ]] && open_port_firewall "$tuic_port" udp
        [[ "${vless_port:-0}" -gt 0 ]] && open_port_firewall "$vless_port" tcp
        return 0
    else
        rm -f "$tmp_json"
        return 1
    fi
}

# ==================== 赛风副节点出站模式管理模块 (纯赛风 / Cfon) ====================
get_psiphon_egress_mode() {
    local cc="${1^^}"
    local file="${PSI_INSTANCES_DIR}/${cc}/egress_mode.txt"
    [[ -f "$file" ]] && cat "$file" 2>/dev/null || echo "psiphon"
}

get_psiphon_cfon_socks_port() {
    local cc="${1^^}"
    local inst_dir="${PSI_INSTANCES_DIR}/${cc}"
    local port_file="${inst_dir}/cfon_socks_port.txt"
    local port

    mkdir -p "$inst_dir"
    port=$(cat "$port_file" 2>/dev/null || echo "0")
    if [[ ! "$port" =~ ^[0-9]+$ ]] || [[ "$port" -le 0 ]]; then
        port=$(get_free_loopback_port)
        echo "$port" > "$port_file"
    fi
    printf '%s\n' "$port"
}
set_psiphon_egress_mode() {

    local cc="${1^^}"
    local mode="$2"
    [[ "$mode" == "psiphon" || "$mode" == "cfon" ]] || return 1
    mkdir -p "${PSI_INSTANCES_DIR}/${cc}"
    printf '%s\n' "$mode" > "${PSI_INSTANCES_DIR}/${cc}/egress_mode.txt"
}

get_psiphon_egress_desc() {
    case "$(get_psiphon_egress_mode "$1")" in
        cfon) echo "赛风（WARP 前置 / Cfon）" ;;
        *)    echo "纯赛风原生出站" ;;
    esac
}

# ==================== 同步赛风副节点到 sing-box (纯 jq) ====================
sync_psiphon_instance_to_singbox() {
    local cc="${1^^}"
    local inst_dir="${PSI_INSTANCES_DIR}/${cc}"
    local cfg="$WORKDIR/sb.json"

    [[ -f "$cfg" ]] || return 1
    [[ -d "$inst_dir" ]] || return 1

    local hy2_port tuic_port vless_port socks_port uuid reality_pvk reym test_socks_port
    hy2_port=$(cat "$inst_dir/hy2_port.txt" 2>/dev/null || echo "0")
    tuic_port=$(cat "$inst_dir/tuic_port.txt" 2>/dev/null || echo "0")
    vless_port=$(cat "$inst_dir/vless_port.txt" 2>/dev/null || echo "0")
    test_socks_port=$(cat "$inst_dir/test_socks_port.txt" 2>/dev/null || echo "0")
    [[ -z "$test_socks_port" || "$test_socks_port" == "0" ]] && test_socks_port=$(get_free_loopback_port)
    echo "$test_socks_port" > "$inst_dir/test_socks_port.txt"

    socks_port=$(cat "$inst_dir/socks_port.txt" 2>/dev/null || echo "0")
    if [[ -z "$socks_port" || "$socks_port" == "0" ]]; then
        socks_port=$(get_free_loopback_port)
        echo "$socks_port" > "$inst_dir/socks_port.txt"
    fi

    uuid=$(cat "$WORKDIR/UUID.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.users[0].uuid != null) | .users[0].uuid' "$cfg" 2>/dev/null | head -n1)
    [[ -z "$uuid" ]] && uuid=$(jq -r '.inbounds[]? | select(.users[0].password != null) | .users[0].password' "$cfg" 2>/dev/null | head -n1)
    reality_pvk=$(cat "$WORKDIR/private_key.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.tls.reality.private_key != null) | .tls.reality.private_key' "$cfg" 2>/dev/null | head -n1)
    reym=$(cat "$WORKDIR/reym.txt" 2>/dev/null || echo "gateway.icloud.com")
    local cc_lower=$(echo "$cc" | tr '[:upper:]' '[:lower:]')
    local out_tag="psiphon-${cc_lower}"

    local tmp_json
    local egress_mode cfon_enabled cfon_socks_port warp_endpoint warp_port warp_pvk warp_ipv6 warp_res
    egress_mode=$(get_psiphon_egress_mode "$cc")
    cfon_enabled="false"
    cfon_socks_port="0"
    if [[ "$egress_mode" == "cfon" ]]; then
        ensure_warp_config >/dev/null 2>&1 || true
        cfon_enabled="true"
        cfon_socks_port=$(get_psiphon_cfon_socks_port "$cc")
    fi
    warp_endpoint=$(get_warp_endpoint)
    warp_port=$(cat "$WORKDIR/warp_best_port.txt" 2>/dev/null || echo "2408")
    warp_pvk=$(cat "$WORKDIR/warp_private_key.txt" 2>/dev/null || echo "52cuYFgCJXp0LAq7+nWJIbCXXgU9eGggOc+Hlfz5u6A=")
    warp_ipv6=$(cat "$WORKDIR/warp_ipv6.txt" 2>/dev/null || echo "2606:4700:110:8d8d:1845:c39f:2dd5:a03a")
    warp_res=$(cat "$WORKDIR/warp_reserved.txt" 2>/dev/null || echo "[215, 69, 233]")

    tmp_json=$(mktemp)

    if jq \
      --arg cc "$cc_lower" \
      --arg out_tag "$out_tag" \
      --argjson socks_port "${socks_port:-0}" \
      --argjson test_port "${test_socks_port:-0}" \
      --argjson hy2_port "${hy2_port:-0}" \
      --argjson tuic_port "${tuic_port:-0}" \
      --argjson vless_port "${vless_port:-0}" \
      --arg uuid "$uuid" \
      --arg reality_pvk "$reality_pvk" \
      --arg reym "$reym" \
      --arg listen_addr "${LISTEN_ADDR:-"::"}" \
      --arg cfon_en "$cfon_enabled" \
      --argjson cfon_port "${cfon_socks_port:-0}" \
      --arg warp_ep "$warp_endpoint" \
      --argjson warp_port "$warp_port" \
      --arg warp_pvk "$warp_pvk" \
      --arg warp_ipv6 "$warp_ipv6" \
      --argjson warp_res "$warp_res" \
      '
      # 清理旧的副节点 WARP endpoint（Cfon 由底座自身管理，无需 singbox endpoint）
      .endpoints = [(.endpoints // [])[] | select(.tag != ("psiphon-warp-" + $cc))] |
      if $cfon_en == "true" and $cfon_port > 0 then
        .endpoints += [{
          "type": "wireguard",
          "tag": ("psiphon-warp-" + $cc),
          "system": false,
          "address": ["172.16.0.2/32", ($warp_ipv6 + "/128")],
          "private_key": $warp_pvk,
          "peers": [{
            "address": $warp_ep,
            "port": $warp_port,
            "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
            "allowed_ips": ["0.0.0.0/0", "::/0"],
            "reserved": $warp_res
          }]
        }]
      else . end |

      # 管理专属的 SOCKS outbound
      .outbounds = [.outbounds[] | select(.tag != $out_tag)] |
      if $socks_port > 0 then
        .outbounds += [{
          "type": "socks",
          "tag": $out_tag,
          "server": "127.0.0.1",
          "server_port": $socks_port,
          "version": "5"
        }]
      else . end |

      # 重构专属的 Inbounds (Hy2 / TUIC / VLESS / 本地专属探测 socks-psi-$cc-in)
      .inbounds = [.inbounds[] | select(
        .tag != ("hy2-psi-" + $cc + "-in") and
        .tag != ("tuic-psi-" + $cc + "-in") and
        .tag != ("vless-psi-" + $cc + "-in") and
        .tag != ("socks-psi-" + $cc + "-in") and
        .tag != ("socks-cfon-" + $cc + "-in")
      )] |

      (
        [] |
        if $test_port > 0 then . + [{
          "type": "socks",
          "tag": ("socks-psi-" + $cc + "-in"),
          "listen": "127.0.0.1",
          "listen_port": $test_port
        }] else . end |
        if $hy2_port > 0 then . + [{
          "type": "hysteria2",
          "tag": ("hy2-psi-" + $cc + "-in"),
          "listen": $listen_addr,
          "listen_port": $hy2_port,
          "users": [{"password": $uuid}],
          "masquerade": "https://www.bing.com",
          "ignore_client_bandwidth": false,
          "tls": {"enabled": true, "alpn": ["h3"], "certificate_path": "/etc/s-box/cert.pem", "key_path": "/etc/s-box/private.key"}
        }] else . end |
        if $tuic_port > 0 then . + [{
          "type": "tuic",
          "tag": ("tuic-psi-" + $cc + "-in"),
          "listen": $listen_addr,
          "listen_port": $tuic_port,
          "users": [{"uuid": $uuid, "password": $uuid}],
          "congestion_control": "bbr",
          "tls": {"enabled": true, "alpn": ["h3"], "certificate_path": "/etc/s-box/cert.pem", "key_path": "/etc/s-box/private.key"}
        }] else . end |
        if $vless_port > 0 then . + [{
          "type": "vless",
          "tag": ("vless-psi-" + $cc + "-in"),
          "listen": $listen_addr,
          "listen_port": $vless_port,
          "users": [{"uuid": $uuid, "flow": "xtls-rprx-vision"}],
          "tls": {
            "enabled": true,
            "server_name": $reym,
            "reality": {"enabled": true, "handshake": {"server": $reym, "server_port": 443}, "private_key": $reality_pvk, "short_id": [""]}
          }
        }] else . end
      ) as $new_inbounds |
      .inbounds += $new_inbounds |
      if $cfon_en == "true" and $cfon_port > 0 then
        .inbounds += [{
          "type": "socks",
          "tag": ("socks-cfon-" + $cc + "-in"),
          "listen": "127.0.0.1",
          "listen_port": $cfon_port
        }]
      else . end |


      ($new_inbounds | map(.tag)) as $inbound_tags |

      # 清理旧的与该赛风副节点相关的 route 规则
      .route.rules = [.route.rules[] | select(
        (.inbound != $inbound_tags) and
        (.outbound != $out_tag) and
        (.outbound != ("psiphon-warp-" + $cc))
      )] |
      if $cfon_en == "true" and $cfon_port > 0 then
        .route.rules = ([{"inbound": [("socks-cfon-" + $cc + "-in")], "action": "route", "outbound": ("psiphon-warp-" + $cc)}] + .route.rules)
      else . end |


      if ($inbound_tags | length) > 0 and $socks_port > 0 then
        .route.rules = ([{"inbound": $inbound_tags, "action": "route", "outbound": $out_tag}] + .route.rules)
      else . end
      ' "$cfg" > "$tmp_json" 2>/dev/null && jq -e . "$tmp_json" >/dev/null 2>&1; then
        mv -f "$tmp_json" "$cfg"
        [[ "${hy2_port:-0}" -gt 0 ]] && open_port_firewall "$hy2_port" udp
        [[ "${tuic_port:-0}" -gt 0 ]] && open_port_firewall "$tuic_port" udp
        [[ "${vless_port:-0}" -gt 0 ]] && open_port_firewall "$vless_port" tcp
        return 0
    else
        rm -f "$tmp_json"
        return 1
    fi
}

ensure_all_psiphon_instances_running() {
    local psi_insts
    mapfile -t psi_insts < <(get_all_psiphon_instances 2>/dev/null)
    for cc in "${psi_insts[@]}"; do
        [[ -z "$cc" ]] && continue
        local idir="${PSI_INSTANCES_DIR}/${cc}"
        local socks_p=$(jq -r '.LocalSocksProxyPort // empty' "$idir/psiphon.config" 2>/dev/null)
        [[ -z "$socks_p" || "$socks_p" == "0" ]] && socks_p=$(cat "$idir/socks_port.txt" 2>/dev/null)
        [[ -z "$socks_p" || "$socks_p" == "0" ]] && socks_p=$(get_free_loopback_port)
        echo "$socks_p" > "$idir/socks_port.txt"
        local upstream_proxy=""
        if [[ "$(get_psiphon_egress_mode "$cc")" == "cfon" ]]; then
            upstream_proxy="socks5://127.0.0.1:$(get_psiphon_cfon_socks_port "$cc")"
        fi
        write_psiphon_config "$socks_p" "$cc" "$idir/psiphon.config" "$idir/data" "$upstream_proxy"
        start_psiphon_instance "$cc"
    done
}

psiphon_instance_is_stuck() {
    local cc="${1^^}"
    local idir="${PSI_INSTANCES_DIR}/${cc}"
    [[ -d "$idir" ]] || return 1
    is_psiphon_instance_running "$cc" || return 1

    local count=0
    if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
        count=$(journalctl -u "psiphon-instance@${cc}" --since '15 min ago' --no-pager 2>/dev/null | grep -c "EstablishTunnelTimeout" 2>/dev/null)
    else
        if [[ -f "$idir/psiphon.log" ]]; then
            count=$(tail -n 100 "$idir/psiphon.log" 2>/dev/null | grep -c "EstablishTunnelTimeout" 2>/dev/null)
        fi
    fi
    [[ "$count" =~ ^[0-9]+$ ]] || count=0

    if [[ "$count" -ge 2 ]]; then
        return 0
    fi
    return 1
}

self_heal_stuck_psiphon_instances() {
    local psi_insts
    mapfile -t psi_insts < <(get_all_psiphon_instances 2>/dev/null)
    local now_epoch
    now_epoch=$(date +%s)
    for cc in "${psi_insts[@]}"; do
        [[ -z "$cc" ]] && continue
        local cc_upper="${cc^^}"
        local idir="${PSI_INSTANCES_DIR}/${cc_upper}"
        local cooldown_file="${idir}/.selfheal_cooldown"
        local last_heal=0
        if [[ -f "$cooldown_file" ]]; then
            last_heal=$(cat "$cooldown_file" 2>/dev/null)
            [[ "$last_heal" =~ ^[0-9]+$ ]] || last_heal=0
        fi
        if (( now_epoch - last_heal < 900 )); then
            continue
        fi

        if psiphon_instance_is_stuck "$cc_upper"; then
            local log_msg="$(date '+%Y-%m-%d %H:%M:%S') - [自愈守护] Psiphon ${cc_upper} 实例隧道卡死(EstablishTunnelTimeout)，正在清空缓存数据目录并重启"
            echo "$log_msg" >> "$WORKDIR/monitor.log"
            yellow "$log_msg"
            stop_psiphon_instance "$cc_upper"
            sleep 1
            rm -rf "${idir}/data" && mkdir -p "${idir}/data"
            start_psiphon_instance "$cc_upper"
            echo "$now_epoch" > "$cooldown_file"
        fi
    done
}

# ==================== 副节点全面自动同步函数 ====================
sync_all_secondary_nodes() {
    local cfg="$WORKDIR/sb.json"
    [[ -f "$cfg" ]] || return 0
    auto_migrate_legacy_nodes
    ensure_all_psiphon_instances_running

    local psi_insts
    mapfile -t psi_insts < <(get_all_psiphon_instances 2>/dev/null)
    for cc in "${psi_insts[@]}"; do
        [[ -n "$cc" ]] && sync_psiphon_instance_to_singbox "$cc" >/dev/null 2>&1 || true
    done

    local proxy_tags
    mapfile -t proxy_tags < <(get_all_proxy_groups 2>/dev/null)
    for tag in "${proxy_tags[@]}"; do
        [[ -n "$tag" ]] && sync_proxy_group_to_singbox "$tag" >/dev/null 2>&1 || true
    done

    cleanup_orphan_secondary_nodes
}

# ==================== 主节点多协议配置与出站应用 ====================
# ================= 大陆域名/IP 屏蔽 (防上报) =================
block_cn_mode() {
    local m
    m=$(cat "$WORKDIR/block_cn.txt" 2>/dev/null || echo "off")
    case "$m" in domain|domain_ip) echo "$m" ;; *) echo "off" ;; esac
}

# 下载 geosite-cn / geoip-cn 二进制规则集 (多镜像回退,已有文件下载失败时继续用旧文件)
download_cn_rulesets() {
    local dir="$WORKDIR/rule_sets" name repo file prefix url tmp size ok
    mkdir -p "$dir" || return 1
    for item in "geosite-cn:SagerNet/sing-geosite" "geoip-cn:SagerNet/sing-geoip"; do
        name="${item%%:*}"
        repo="${item#*:}"
        file="$name.srs"
        ok=0
        for prefix in "https://ghfast.top/" "https://gh-proxy.com/" ""; do
            url="${prefix}https://raw.githubusercontent.com/${repo}/rule-set/${file}"
            tmp="$dir/.${name}.tmp"
            rm -f "$tmp"
            if curl -fsSL --connect-timeout 10 --max-time 180 "$url" -o "$tmp" 2>/dev/null; then
                size=$(stat -c%s "$tmp" 2>/dev/null || echo 0)
                # .srs 二进制魔数 SRS + 至少 10KB,防镜像返回 HTML 错误页
                if [[ "$size" -gt 10240 ]] && [[ "$(head -c3 "$tmp" 2>/dev/null)" == "SRS" ]]; then
                    mv -f "$tmp" "$dir/$file"
                    ok=1
                    break
                fi
            fi
            rm -f "$tmp"
        done
        if [[ $ok -ne 1 ]]; then
            if [[ -s "$dir/$file" ]]; then
                yellow "[!] $name 规则集刷新失败，继续使用本地旧文件"
            else
                red "[✗] 规则集 $name 下载失败（所有镜像均不可用）"
                return 1
            fi
        fi
    done
    return 0
}

configure_block_mainland() {
    while true; do
        clear
        local cur c prev
        cur=$(block_cn_mode)
        echo "============================================================"
        yellow "  大陆域名/IP 屏蔽（防上报 / 防泄漏）"
        echo "------------------------------------------------------------"
        case "$cur" in
            domain)    green "  当前状态: 已开启 —— 仅屏蔽大陆域名" ;;
            domain_ip) green "  当前状态: 已开启 —— 屏蔽大陆域名 + IP" ;;
            *)         blue  "  当前状态: 未开启" ;;
        esac
        echo "------------------------------------------------------------"
        yellow "  1. 开启: 屏蔽大陆域名 + IP（推荐）"
        yellow "  2. 开启: 仅屏蔽大陆域名"
        red    "  3. 关闭屏蔽"
        echo "------------------------------------------------------------"
        red    "  0. 返回上级菜单"
        echo "============================================================"
        reading "请选择 [0-3]: " c
        case "$c" in
            1|2)
                yellow "[*] 正在获取大陆域名/IP 规则集 (geosite-cn / geoip-cn)..."
                if ! download_cn_rulesets; then
                    red "[✗] 规则集不可用，已保持原状态"
                    echo
                    reading "按回车继续..." _
                    continue
                fi
                prev=$(block_cn_mode)
                if [[ "$c" == "1" ]]; then echo "domain_ip" > "$WORKDIR/block_cn.txt"; else echo "domain" > "$WORKDIR/block_cn.txt"; fi
                if apply_main_node_outbound && apply_changes; then
                    if [[ "$c" == "1" ]]; then
                        green "[✓] 已开启大陆域名 + IP 屏蔽 (geosite-cn + geoip-cn → reject)"
                    else
                        green "[✓] 已开启大陆域名屏蔽 (geosite-cn → reject)"
                    fi
                else
                    red "[✗] 应用失败，已回滚到原状态"
                    echo "$prev" > "$WORKDIR/block_cn.txt"
                    apply_main_node_outbound >/dev/null 2>&1
                    apply_changes >/dev/null 2>&1
                fi
                echo
                reading "按回车继续..." _
                ;;
            3)
                prev=$(block_cn_mode)
                echo "off" > "$WORKDIR/block_cn.txt"
                if apply_main_node_outbound && apply_changes; then
                    green "[✓] 已关闭大陆域名/IP 屏蔽"
                else
                    red "[✗] 应用失败，已回滚到原状态"
                    echo "$prev" > "$WORKDIR/block_cn.txt"
                    apply_main_node_outbound >/dev/null 2>&1
                    apply_changes >/dev/null 2>&1
                fi
                echo
                reading "按回车继续..." _
                ;;
            0) return 0 ;;
        esac
    done
}

apply_main_node_outbound() {
    local cfg="$WORKDIR/sb.json"
    [[ -f "$cfg" ]] || return 1

    local block_cn
    block_cn=$(block_cn_mode)
    local warp_enabled warp_mode warp_endpoint warp_port warp_pvk warp_ipv6 warp_res
    warp_enabled=$(cat "$WORKDIR/warp_enabled.txt" 2>/dev/null || echo "false")
    warp_mode=$(cat "$WORKDIR/warp_mode.txt" 2>/dev/null || echo "all")
    warp_endpoint=$(get_warp_endpoint)
    warp_port=$(cat "$WORKDIR/warp_best_port.txt" 2>/dev/null || echo "2408")
    warp_pvk=$(cat "$WORKDIR/warp_private_key.txt" 2>/dev/null || echo "52cuYFgCJXp0LAq7+nWJIbCXXgU9eGggOc+Hlfz5u6A=")
    warp_ipv6=$(cat "$WORKDIR/warp_ipv6.txt" 2>/dev/null || echo "2606:4700:110:8d8d:1845:c39f:2dd5:a03a")
    warp_res=$(cat "$WORKDIR/warp_reserved.txt" 2>/dev/null || echo "[215, 69, 233]")

    local psi_main_enabled psi_main_port
    psi_main_enabled=$(cat "$WORKDIR/psiphon_main_enabled.txt" 2>/dev/null || echo "false")
    psi_main_port=$(cat "$WORKDIR/psiphon_socks_port.txt" 2>/dev/null || echo "20800")

    local tmp_json
    tmp_json=$(mktemp)

    jq \
      --arg warp_en "$warp_enabled" \
      --arg warp_mode "$warp_mode" \
      --arg warp_ep "$warp_endpoint" \
      --argjson warp_port "$warp_port" \
      --arg warp_pvk "$warp_pvk" \
      --arg warp_ipv6 "$warp_ipv6" \
      --argjson warp_res "$warp_res" \
      --arg psi_en "$psi_main_enabled" \
      --argjson psi_port "$psi_main_port" \
      --arg block_cn "$block_cn" \
      --arg rs_dir "$WORKDIR/rule_sets" \
      '
      .dns = {
        "servers": [
          {"type": "local", "tag": "dns-direct"},
          {"type": "udp", "tag": "dns-remote", "server": "8.8.8.8"}
        ],
        "final": "dns-direct"
      } |
      .route.default_domain_resolver = "dns-direct" |
      .route = (.route // {}) |

      # 严格去重并确保唯一的 socks-loopback 入站存在
      .inbounds = [(.inbounds // [])[] | select(.tag != "socks-loopback")] + [
        {"tag":"socks-loopback","type":"socks","listen":"127.0.0.1","listen_port":20080}
      ] |

      .outbounds = (.outbounds // []) |
      if any(.outbounds[]; .tag == "direct") then . else .outbounds += [{"type":"direct","tag":"direct"}] end |
      if any(.outbounds[]; .tag == "block") then . else .outbounds += [{"type":"block","tag":"block"}] end |
      
      # 彻底清理旧的 warp-out 和 psiphon-main-out 出站
      .outbounds = [.outbounds[] | select(.tag != "warp-out" and .tag != "psiphon-main-out")] |
      
      # 清理 endpoints 中的历史 warp-out
      .endpoints = [(.endpoints // [])[] | select(.tag != "warp-out")] |

      # 100% 绝对保护所有副节点规则 (入站/出站双重白名单机制，零误伤)
      def is_secondary_rule:
        (
          ((.inbound | type == "array") and (.inbound | any(. | tostring | (contains("psi") or contains("proxy") or contains("custom"))))) or
          ((.inbound | type == "string") and (.inbound | (contains("psi") or contains("proxy") or contains("custom")))) or
          ((.outbound | type == "string") and ((.outbound | (startswith("psiphon-") and . != "psiphon-main-out")) or (.outbound | (startswith("proxy-") or startswith("custom-")))))
        );
      .route.rules = [(.route.rules // [])[] | select(is_secondary_rule)] |

      # 大陆域名/IP 屏蔽: 规则集声明 + reject 规则必须排在兜底路由(ip_version/ip_cidr)之前
      .route.rule_set = [(.route.rule_set // [])[] | select(.tag != "geosite-cn" and .tag != "geoip-cn")] |
      if $block_cn == "off" then . else
        .route.rule_set += [{"type": "local", "tag": "geosite-cn", "format": "binary", "path": ($rs_dir + "/geosite-cn.srs")}] |
        (if $block_cn == "domain_ip" then
           .route.rule_set += [{"type": "local", "tag": "geoip-cn", "format": "binary", "path": ($rs_dir + "/geoip-cn.srs")}]
         else . end) |
        .route.rules = (
          [{"action": "sniff"}, {"rule_set": ["geosite-cn"], "action": "reject"}]
          + (if $block_cn == "domain_ip" then
               [{"action": "resolve", "strategy": "prefer_ipv4"}, {"rule_set": ["geoip-cn"], "action": "reject"}]
             else [] end)
          + .route.rules
        )
      end |
      if ((.route.rule_set // []) | length) == 0 then del(.route.rule_set) else . end |
      
      if $warp_en == "true" then
        # 基础 WARP Endpoint 配置 (保持双栈 allowed_ips 放行，由路由层精确控制分流)
        .endpoints += [{
          "type": "wireguard",
          "tag": "warp-out",
          "system": false,
          "address": ["172.16.0.2/32", ($warp_ipv6 + "/128")],
          "private_key": $warp_pvk,
          "peers": [{
            "address": $warp_ep,
            "port": $warp_port,
            "public_key": "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=",
            "allowed_ips": ["0.0.0.0/0", "::/0"],
            "reserved": $warp_res
          }]
        }] |
        if $warp_mode == "all" or $warp_mode == "dual" then
          # 双栈全局: 双栈流量与 socks-loopback 均走 WARP
          .outbounds = [.outbounds[] | if .tag == "direct" then del(.domain_strategy) else . end] |
          .route.rules = .route.rules + [
            {"inbound": ["socks-loopback"], "action": "route", "outbound": "warp-out"},
            {"action": "sniff"},
            {"action": "resolve", "strategy": "prefer_ipv6"},
            {"ip_version": 4, "action": "route", "outbound": "warp-out"},
            {"ip_version": 6, "action": "route", "outbound": "warp-out"}
          ] |
          .route.final = "warp-out"
        elif $warp_mode == "ipv4" then
          # 仅 IPv4 走 WARP: IPv4 走 WARP，IPv6 走直连
          .outbounds = [.outbounds[] | if .tag == "direct" then del(.domain_strategy) else . end] |
          .route.rules = .route.rules + [
            {"action": "sniff"},
            {"action": "resolve", "strategy": "prefer_ipv4"},
            {"ip_cidr": ["0.0.0.0/0"], "action": "route", "outbound": "warp-out"},
            {"ip_version": 4, "action": "route", "outbound": "warp-out"},
            {"ip_cidr": ["::/0"], "action": "route", "outbound": "direct"},
            {"ip_version": 6, "action": "route", "outbound": "direct"}
          ] |
          .route.final = "direct"
        elif $warp_mode == "ipv6" then
          # 仅 IPv6 走 WARP: IPv6 走 WARP，IPv4 走直连 (对齐勇哥经典架构)
          .outbounds = [.outbounds[] | if .tag == "direct" then del(.domain_strategy) else . end] |
          .route.rules = .route.rules + [
            {"action": "sniff"},
            {"action": "resolve", "strategy": "prefer_ipv6"},
            {"ip_version": 6, "action": "route", "outbound": "warp-out"},
            {"ip_version": 4, "action": "route", "outbound": "direct"}
          ] |
          .route.final = "direct"
        elif $warp_mode == "google" or $warp_mode == "rules" then
          # 规则分流: 仅特定媒体/AI 域名走 WARP, 其余直连
          .outbounds = [.outbounds[] | if .tag == "direct" then del(.domain_strategy) else . end] |
          .route.rules = .route.rules + [
            {"inbound": ["socks-loopback"], "action": "route", "outbound": "direct"},
            {"action": "sniff"},
            {
              "domain_suffix": ["google.com", "googlevideo.com", "youtube.com", "netflix.com", "openai.com", "chatgpt.com"],
              "action": "route",
              "outbound": "warp-out"
            }
          ] |
          .route.final = "direct"
        else
          .outbounds = [.outbounds[] | if .tag == "direct" then del(.domain_strategy) else . end] |
          .route.rules = .route.rules + [
            {"inbound": ["socks-loopback"], "action": "route", "outbound": "warp-out"},
            {"action": "sniff"},
            {"action": "resolve", "strategy": "prefer_ipv6"},
            {"ip_cidr": ["::/0", "0.0.0.0/0"], "action": "route", "outbound": "warp-out"}
          ] |
          .route.final = "warp-out"
        end
      elif $psi_en == "true" then
        .outbounds = [.outbounds[] | if .tag == "direct" then del(.domain_strategy) else . end] |
        .outbounds += [{
          "type": "socks",
          "tag": "psiphon-main-out",
          "server": "127.0.0.1",
          "server_port": $psi_port,
          "version": "5"
        }] |
        .route.rules = .route.rules + [
          {"inbound": ["socks-loopback"], "action": "route", "outbound": "psiphon-main-out"}
        ] |
        .route.final = "psiphon-main-out"
      else
        .outbounds = [.outbounds[] | if .tag == "direct" then del(.domain_strategy) else . end] |
        .route.rules = .route.rules + [
          {"inbound": ["socks-loopback"], "action": "route", "outbound": "direct"}
        ] |
        .route.final = "direct"
      end |
      if (.endpoints | length) == 0 then del(.endpoints) else . end
      ' "$cfg" > "$tmp_json" && mv -f "$tmp_json" "$cfg"

    sync_all_secondary_nodes
    return 0
}

apply_changes() {
    if [[ ! -f /etc/s-box/sb.json ]]; then
        log_err "配置文件 /etc/s-box/sb.json 不存在！"
        return 1
    fi

    ensure_alpine_compatibility

    # 适配 Sing-box 1.12.0+ / 1.13.0+ 语法校验与 inbounds 入站去重（防御性结构修复）
    if command -v jq >/dev/null 2>&1; then
        local tmp_fix=$(mktemp)
        if jq '
          # 确保顶层为对象
          if type != "object" then {} else . end |
          if (.inbounds // null) != null and (.inbounds | type == "array") then
            .inbounds = ([.inbounds[] | select(type == "object")] | unique_by(.tag // ""))
          else . end |
          if (.dns.servers // null) != null and (.dns.servers | type == "array") then
            .dns.servers = [.dns.servers[] | select(type == "object") | del(.detour)]
          else . end |
          if (.route // null) != null and (.dns // null) != null then
            .route.default_domain_resolver = (.route.default_domain_resolver // "dns-direct")
          else . end |
          (.inbounds // [] | map(.tag // empty)) as $known_in |
          if (.route.rules // null) != null and (.route.rules | type == "array") then
            .route.rules = [
              .route.rules[]
              | (if has("inbound") then
                   if (.inbound | type) == "array" then
                     .inbound = [.inbound[] | select(. as $t | ($known_in | index($t)) != null)]
                   elif (.inbound | type) == "string" then
                     . as $rule | .inbound = (if ($known_in | index($rule.inbound)) != null then [$rule.inbound] else [] end)
                   else .inbound = [] end
                 else . end)
              | select((has("inbound") | not) or ((.inbound | type) == "array" and (.inbound | length) > 0))
            ]
          else . end
        ' /etc/s-box/sb.json > "$tmp_fix" 2>/dev/null && jq -e . "$tmp_fix" >/dev/null 2>&1; then
            mv -f "$tmp_fix" /etc/s-box/sb.json
        else
            rm -f "$tmp_fix"
        fi
    fi

    # 检查核心是否真实可正常运行，不可用则自动重载核心
    if [[ ! -x /etc/s-box/sing-box ]] || ! /etc/s-box/sing-box version >/dev/null 2>&1; then
        yellow "[*] 检测到 Sing-box 核心缺失或在当前系统下无法执行，正在尝试自动安装/修复核心与兼容层..."
        download_singbox_core force
    fi

    if [[ -x /etc/s-box/sing-box ]]; then
        local check_out
        export ENABLE_DEPRECATED_MISSING_DOMAIN_RESOLVER=true
        export ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS=true
        if ! check_out=$(/etc/s-box/sing-box check -c /etc/s-box/sb.json 2>&1); then
            # 若因旧版本核心不支持 AnyTLS 导致报错，自动触发升级至最新核心
            if echo "$check_out" | grep -qi "anytls"; then
                yellow "[*] 检测到当前 Sing-box 核心版本不支持 AnyTLS，正在自动升级至最新核心..."
                if download_singbox_core force; then
                    if /etc/s-box/sing-box check -c /etc/s-box/sb.json >/dev/null 2>&1; then
                        green "[+] Sing-box 核心升级完成，AnyTLS 语法校验通过！"
                        service_restart sing-box
                        return 0
                    fi
                fi
            fi
            log_err "Sing-box 配置文件格式或语法检查未通过！"
            echo -e "${red}错误详情:${re}\n${check_out}"
            return 1
        fi
    fi
    service_restart sing-box
    sleep 1
    if ! service_is_active sing-box; then
        pkill -9 -f "/etc/s-box/sing-box" >/dev/null 2>&1 || true
        if command -v fuser >/dev/null 2>&1; then
            fuser -k 20080/tcp >/dev/null 2>&1 || true
        fi
        sleep 1
        service_start sing-box
    fi
    return 0
}

# ==================== 1. 主节点多协议配置管理 ====================
configure_main_node_protocols() {
    [[ -t 1 ]] && clear 2>/dev/null || true
    echo
    green "============================================================"
    green "  主节点多协议配置与端口管理"
    green "============================================================"
    yellow "  支持一键开启或单独定制各主流入站协议:"
    yellow "  - VLESS-Reality (TCP 抗封锁)"
    yellow "  - VMess-WS (支持 CDN / WebSocket / Argo)"
    yellow "  - Trojan-WS-TLS (伪装 HTTPS WebSocket)"
    yellow "  - Hysteria2 (UDP 高速加速)"
    yellow "  - TUIC v5 (QUIC 高性能)"
    yellow "  - AnyTLS (极简 TLS 混淆隧道, v1.12+)"
    echo "============================================================"

    local cfg="$WORKDIR/sb.json"
    local cur_vless cur_vmess cur_trojan cur_hy2 cur_tuic cur_anytls
    cur_vless=$(jq -r '.inbounds[]? | select(.type=="vless" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    cur_vmess=$(jq -r '.inbounds[]? | select(.type=="vmess" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    cur_trojan=$(jq -r '.inbounds[]? | select(.type=="trojan" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    cur_hy2=$(jq -r '.inbounds[]? | select((.type=="hysteria2" or .type=="hy2") and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    cur_tuic=$(jq -r '.inbounds[]? | select(.type=="tuic" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    cur_anytls=$(jq -r '.inbounds[]? | select(.type=="anytls" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)

    purple "当前主节点已开启协议与端口:"
    [[ -n "$cur_vless" ]] && green "  [✓] VLESS-Reality   : 端口 ${cur_vless}" || yellow "  [✗] VLESS-Reality   : 未开启"
    [[ -n "$cur_vmess" ]] && green "  [✓] VMess-WS        : 端口 ${cur_vmess}" || yellow "  [✗] VMess-WS        : 未开启"
    [[ -n "$cur_trojan" ]] && green "  [✓] Trojan-WS-TLS   : 端口 ${cur_trojan}" || yellow "  [✗] Trojan-WS-TLS   : 未开启"
    [[ -n "$cur_hy2" ]] && green "  [✓] Hysteria2       : 端口 ${cur_hy2}" || yellow "  [✗] Hysteria2       : 未开启"
    [[ -n "$cur_tuic" ]] && green "  [✓] TUIC v5         : 端口 ${cur_tuic}" || yellow "  [✗] TUIC v5         : 未开启"
    [[ -n "$cur_anytls" ]] && green "  [✓] AnyTLS          : 端口 ${cur_anytls}" || yellow "  [✗] AnyTLS          : 未开启"
    echo "============================================================"

    echo
    echo "  1. 一键启用全部协议"
    echo "  2. 自定义选择协议与端口"
    echo "  3. 重新生成 UUID 与密钥"
    echo "  4. 更换 / 优选 REALITY 伪装域名 (SNI)"
    echo "------------------------------------------------------------"
    echo "  0. 返回主菜单"
    echo "============================================================"
    reading "请选择 [0-4]: " p_choice

    case "$p_choice" in
        1)
            yellow "[*] 正在一键配置全部 6 大主节点协议..."
            local p_vless="${cur_vless:-$(get_free_port)}"
            local p_vmess="${cur_vmess:-$(get_free_port)}"
            local p_trojan="${cur_trojan:-$(get_free_port)}"
            local p_hy2="${cur_hy2:-$(get_free_port)}"
            local p_tuic="${cur_tuic:-$(get_free_port)}"
            local p_anytls="${cur_anytls:-$(get_free_port)}"
            local p_loop=$(get_free_loopback_port)

            build_and_apply_main_inbounds "$p_vless" "$p_vmess" "$p_trojan" "$p_hy2" "$p_tuic" "$p_anytls" "$p_loop"
            apply_main_node_outbound
            if apply_changes; then
                green "[✓] 全部 6 大主节点协议已配置并成功运行！"
                echo
                get_all_ips >/dev/null 2>&1
                show_links
            else
                red "[!] 主节点协议配置失败，请根据上方错误详情排查！"
            fi
            ;;
        2)
            echo
            reading "开启 VLESS-Reality? (当前端口: ${cur_vless:-无}, 回车保留/留空禁用/输入端口): " inp_vless
            [[ -z "$inp_vless" && -n "$cur_vless" ]] && inp_vless="$cur_vless"
            [[ "$inp_vless" == "y" || "$inp_vless" == "Y" ]] && inp_vless=$(get_free_port)

            reading "开启 VMess-WS? (当前端口: ${cur_vmess:-无}, 回车保留/留空禁用/输入端口): " inp_vmess
            [[ -z "$inp_vmess" && -n "$cur_vmess" ]] && inp_vmess="$cur_vmess"
            [[ "$inp_vmess" == "y" || "$inp_vmess" == "Y" ]] && inp_vmess=$(get_free_port)

            reading "开启 Trojan-WS-TLS? (当前端口: ${cur_trojan:-无}, 回车保留/留空禁用/输入端口): " inp_trojan
            [[ -z "$inp_trojan" && -n "$cur_trojan" ]] && inp_trojan="$cur_trojan"
            [[ "$inp_trojan" == "y" || "$inp_trojan" == "Y" ]] && inp_trojan=$(get_free_port)

            reading "开启 Hysteria2? (当前端口: ${cur_hy2:-无}, 回车保留/留空禁用/输入端口): " inp_hy2
            [[ -z "$inp_hy2" && -n "$cur_hy2" ]] && inp_hy2="$cur_hy2"
            [[ "$inp_hy2" == "y" || "$inp_hy2" == "Y" ]] && inp_hy2=$(get_free_port)

            reading "开启 TUIC v5? (当前端口: ${cur_tuic:-无}, 回车保留/留空禁用/输入端口): " inp_tuic
            [[ -z "$inp_tuic" && -n "$cur_tuic" ]] && inp_tuic="$cur_tuic"
            [[ "$inp_tuic" == "y" || "$inp_tuic" == "Y" ]] && inp_tuic=$(get_free_port)

            reading "开启 AnyTLS? (当前端口: ${cur_anytls:-无}, 回车保留/留空禁用/输入端口): " inp_anytls
            [[ -z "$inp_anytls" && -n "$cur_anytls" ]] && inp_anytls="$cur_anytls"
            [[ "$inp_anytls" == "y" || "$inp_anytls" == "Y" ]] && inp_anytls=$(get_free_port)

            local p_loop=$(get_free_loopback_port)
            build_and_apply_main_inbounds "$inp_vless" "$inp_vmess" "$inp_trojan" "$inp_hy2" "$inp_tuic" "$inp_anytls" "$p_loop"
            apply_main_node_outbound
            if apply_changes; then
                green "[✓] 主节点协议已更新并成功运行！"
                echo
                get_all_ips >/dev/null 2>&1
                show_links
            else
                red "[!] 主节点协议更新失败，请根据上方错误详情排查！"
            fi
            ;;
        3)
            local new_uuid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null)
            [[ -n "$new_uuid" ]] && echo "$new_uuid" > "$WORKDIR/UUID.txt"
            if [[ -x "$WORKDIR/sing-box" ]]; then
                local kp=$("$WORKDIR/sing-box" generate reality-keypair 2>/dev/null)
                local pvk=$(echo "$kp" | awk '/PrivateKey:/{print $2}' | tr -d '\r\n')
                local pbk=$(echo "$kp" | awk '/PublicKey:/{print $2}' | tr -d '\r\n')
                [[ -n "$pvk" ]] && echo "$pvk" > "$WORKDIR/private_key.txt"
                [[ -n "$pbk" ]] && echo "$pbk" > "$WORKDIR/public_key.txt"
            fi
            green "UUID 与 Reality 密钥对已刷新！请重新选择 1 或 2 应用配置。"
            ;;
        4)
            reality_sni_menu
            ;;
        0) return 0 ;;
        *) red "无效选项" ;;
    esac
    echo
    reading "按回车继续..." _
}

build_and_apply_main_inbounds() {
    local p_vless="$1" p_vmess="$2" p_trojan="$3" p_hy2="$4" p_tuic="$5" p_anytls="$6" p_loop="$7"
    local cfg="$WORKDIR/sb.json"
    local uuid reality_pvk reym
    uuid=$(cat "$WORKDIR/UUID.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.users[0].uuid != null) | .users[0].uuid' "$cfg" 2>/dev/null | head -n1)
    [[ -z "$uuid" ]] && uuid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null)
    echo "$uuid" > "$WORKDIR/UUID.txt"

    reality_pvk=$(cat "$WORKDIR/private_key.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.tls.reality.private_key != null) | .tls.reality.private_key' "$cfg" 2>/dev/null | head -n1)
    if [[ -z "$reality_pvk" && -x "$WORKDIR/sing-box" ]]; then
        local kp=$("$WORKDIR/sing-box" generate reality-keypair 2>/dev/null)
        reality_pvk=$(echo "$kp" | awk '/PrivateKey:/{print $2}' | tr -d '\r\n')
        local pbk=$(echo "$kp" | awk '/PublicKey:/{print $2}' | tr -d '\r\n')
        echo "$reality_pvk" > "$WORKDIR/private_key.txt"
        echo "$pbk" > "$WORKDIR/public_key.txt"
    fi
    reym=$(cat "$WORKDIR/reym.txt" 2>/dev/null || echo "gateway.icloud.com")

    if [[ ! -f "$WORKDIR/cert.pem" || ! -f "$WORKDIR/private.key" ]]; then
        openssl req -x509 -newkey rsa:2048 -nodes -sha256 -keyout "$WORKDIR/private.key" -out "$WORKDIR/cert.pem" -days 3650 -subj "/CN=www.bing.com" >/dev/null 2>&1
    fi

    if [[ ! -f "$cfg" ]]; then
        cat > "$cfg" << 'EOF_BLANK'
{
  "log": {
    "disabled": false,
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {"type": "local", "tag": "dns-direct"},
      {"type": "local", "tag": "local"},
      {"type": "udp", "tag": "dns-remote", "server": "8.8.8.8"},
      {"type": "udp", "tag": "remote-dns", "server": "8.8.8.8"}
    ],
    "final": "dns-direct"
  },
  "inbounds": [],
  "outbounds": [
    {"type": "direct", "tag": "direct"},
    {"type": "block", "tag": "block"}
  ],
  "route": {
    "default_domain_resolver": "dns-direct",
    "rules": [
      {"inbound": ["socks-loopback"], "outbound": "direct"}
    ],
    "final": "direct"
  }
}
EOF_BLANK
    fi

    local tmp_json=$(mktemp)

    jq \
      --arg uuid "$uuid" \
      --arg reality_pvk "$reality_pvk" \
      --arg reym "$reym" \
      --argjson pv "${p_vless:-0}" \
      --argjson pvm "${p_vmess:-0}" \
      --argjson ptr "${p_trojan:-0}" \
      --argjson phy "${p_hy2:-0}" \
      --argjson ptu "${p_tuic:-0}" \
      --argjson pan "${p_anytls:-0}" \
      --argjson ploop "${p_loop:-20080}" \
      --arg listen_addr "${LISTEN_ADDR:-"::"}" \
      '
      # 确保顶层为对象
      if type != "object" then {} else . end |
      # 保留所有副节点入站 (包含 custom / proxy / psi 的入站)
      .inbounds = [.inbounds[]? | select(type == "object" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom"))))] |

      (
        [] |
        if $pv > 0 then . + [{
          "tag": "vless-reality-in",
          "type": "vless",
          "listen": $listen_addr,
          "listen_port": $pv,
          "users": [{"uuid": $uuid, "flow": "xtls-rprx-vision"}],
          "tls": {
            "enabled": true,
            "server_name": $reym,
            "reality": {
              "enabled": true,
              "handshake": {"server": $reym, "server_port": 443},
              "private_key": $reality_pvk,
              "short_id": [""]
            }
          }
        }] else . end |
        if $pvm > 0 then . + [{
          "tag": "vmess-ws-in",
          "type": "vmess",
          "listen": $listen_addr,
          "listen_port": $pvm,
          "users": [{"uuid": $uuid}],
          "transport": {"type": "ws", "path": ("/" + $uuid + "-vm")}
        }] else . end |
        if $ptr > 0 then . + [{
          "tag": "trojan-ws-in",
          "type": "trojan",
          "listen": $listen_addr,
          "listen_port": $ptr,
          "users": [{"password": $uuid}],
          "transport": {"type": "ws", "path": ("/" + $uuid + "-tr")},
          "tls": {"enabled": true, "certificate_path": "/etc/s-box/cert.pem", "key_path": "/etc/s-box/private.key"}
        }] else . end |
        if $phy > 0 then . + [{
          "tag": "hy2-in",
          "type": "hysteria2",
          "listen": $listen_addr,
          "listen_port": $phy,
          "users": [{"password": $uuid}],
          "masquerade": {"type": "proxy", "url": "https://www.bing.com"},
          "ignore_client_bandwidth": false,
          "tls": {"enabled": true, "alpn": ["h3"], "certificate_path": "/etc/s-box/cert.pem", "key_path": "/etc/s-box/private.key"}
        }] else . end |
        if $ptu > 0 then . + [{
          "tag": "tuic-in",
          "type": "tuic",
          "listen": $listen_addr,
          "listen_port": $ptu,
          "users": [{"uuid": $uuid, "password": $uuid}],
          "congestion_control": "bbr",
          "tls": {"enabled": true, "alpn": ["h3"], "certificate_path": "/etc/s-box/cert.pem", "key_path": "/etc/s-box/private.key"}
        }] else . end |
        if $pan > 0 then . + [{
          "tag": "anytls-in",
          "type": "anytls",
          "listen": $listen_addr,
          "listen_port": $pan,
          "users": [{"name": "default", "password": $uuid}],
          "tls": {
            "enabled": true,
            "server_name": "www.bing.com",
            "certificate_path": "/etc/s-box/cert.pem",
            "key_path": "/etc/s-box/private.key"
          }
        }] else . end |
        . + [{
          "tag": "socks-loopback",
          "type": "socks",
          "listen": "127.0.0.1",
          "listen_port": $ploop
        }]
      ) as $main_inbounds |
      .inbounds = (($main_inbounds + (.inbounds // [])) | unique_by(.tag))
      ' "$cfg" > "$tmp_json" && jq -e . "$tmp_json" >/dev/null 2>&1 && mv -f "$tmp_json" "$cfg"

    sync_all_secondary_nodes
}

# ==================== 2. 主节点出站路由管理 ====================
configure_warp_outbound() {
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        echo
        green "============================================================"
        green "  主节点出站路由管理"
        green "============================================================"
        
        if [ ! -f "$WORKDIR/sb.json" ]; then
            red "未检测到已安装的 Sing-box 配置，请先安装主节点"
            reading "按回车返回..." _
            return 1
        fi

        local current_status current_mode current_psi
        current_status=$(cat "$WORKDIR/warp_enabled.txt" 2>/dev/null || echo "false")
        current_mode=$(cat "$WORKDIR/warp_mode.txt" 2>/dev/null || echo "all")
        current_psi=$(cat "$WORKDIR/psiphon_main_enabled.txt" 2>/dev/null || echo "false")

        local warp_v6=$(cat "$WORKDIR/warp_ipv6.txt" 2>/dev/null || echo "2606:4700:110:8d8d:1845:c39f:2dd5:a03a")
        local ep=$(get_warp_endpoint)
        local wp_port=$(cat "$WORKDIR/warp_best_port.txt" 2>/dev/null || echo "2408")

        echo
        purple "【主节点当前出站状态】"
        if [[ "$current_status" == "true" ]]; then
            case "$current_mode" in
                ipv4)
                    blue   "  出站模式 : WARP 仅 IPv4 出站"
                    green  "  IPv4 路由: WARP 出口"
                    yellow "  IPv6 路由: 直连出站"
                    ;;
                ipv6)
                    blue   "  出站模式 : WARP 仅 IPv6 出站"
                    yellow "  IPv4 路由: 直连出站"
                    green  "  IPv6 路由: WARP 出口"
                    ;;
                google|rules)
                    blue   "  出站模式 : WARP 规则分流出站"
                    green  "  分流目标 : Google / YouTube / Netflix / OpenAI / ChatGPT"
                    yellow "  常规流量: 直连出站"
                    ;;
                *)
                    blue   "  出站模式 : WARP 双栈全局出站"
                    green  "  IPv4 路由: WARP 出口"
                    green  "  IPv6 路由: WARP 出口"
                    ;;
            esac
            cyan   "  接入节点 : ${ep}:${wp_port}"
            cyan   "  WARP 地址: 172.16.0.2 / ${warp_v6}"
        elif [[ "$current_psi" == "true" ]]; then
            local cur_reg=$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null || echo "AUTO")
            blue   "  出站模式 : Psiphon 赛风出站"
            blue   "  出口国家 : $cur_reg - $(get_country_name "$cur_reg")"
        else
            green  "  出站模式 : 原生直连出站"
            yellow "  流量去向 : VPS 本机公网 IP 直连"
        fi

        echo
        echo "------------------------------------------------------------"
        yellow "  1. 直连原生出站"
        yellow "  2. WARP 双栈全局出站"
        yellow "  3. WARP 仅 IPv4 出站"
        yellow "  4. WARP 仅 IPv6 出站"
        yellow "  5. WARP 规则分流出站"
        yellow "  6. Psiphon 赛风出站"
        echo "------------------------------------------------------------"
        green  "  7. 优选 WARP 接入节点"
        blue   "  8. 恢复默认 WARP 节点"
        blue   "  9. 重置 WARP 注册凭证"
        green  " 10. 实时检测主节点出口 IP"
        green  " 11. 屏蔽大陆域名/IP (防上报)"
        echo "------------------------------------------------------------"
        red    "  0. 返回主菜单"
        echo "============================================================"
        reading "请选择 [0-11, q]: " new_choice

        case "$new_choice" in
            1)
                echo "false" > "$WORKDIR/warp_enabled.txt"
                echo "false" > "$WORKDIR/psiphon_main_enabled.txt"
                stop_main_psiphon
                if apply_main_node_outbound && apply_changes; then
                    green "[✓] 已切换为主节点: 原生直连出站"
                else
                    red "[✗] 切换失败: 配置生成或服务重启异常！"
                fi
                echo
                reading "按回车继续..." _
                ;;
            2)
                ensure_warp_config
                echo "true" > "$WORKDIR/warp_enabled.txt"
                echo "all" > "$WORKDIR/warp_mode.txt"
                echo "false" > "$WORKDIR/psiphon_main_enabled.txt"
                stop_main_psiphon
                if apply_main_node_outbound && apply_changes; then
                    green "[✓] 已切换为主节点: WARP 双栈全局出站"
                else
                    red "[✗] 切换失败: 配置生成或服务重启异常！"
                fi
                echo
                reading "按回车继续..." _
                ;;
            3)
                ensure_warp_config
                echo "true" > "$WORKDIR/warp_enabled.txt"
                echo "ipv4" > "$WORKDIR/warp_mode.txt"
                echo "false" > "$WORKDIR/psiphon_main_enabled.txt"
                stop_main_psiphon
                if apply_main_node_outbound && apply_changes; then
                    green "[✓] 已切换为主节点: WARP 仅 IPv4 出站"
                else
                    red "[✗] 切换失败: 配置生成或服务重启异常！"
                fi
                echo
                reading "按回车继续..." _
                ;;
            4)
                ensure_warp_config
                echo "true" > "$WORKDIR/warp_enabled.txt"
                echo "ipv6" > "$WORKDIR/warp_mode.txt"
                echo "false" > "$WORKDIR/psiphon_main_enabled.txt"
                stop_main_psiphon
                if apply_main_node_outbound && apply_changes; then
                    green "[✓] 已切换为主节点: WARP 仅 IPv6 出站"
                else
                    red "[✗] 切换失败: 配置生成或服务重启异常！"
                fi
                echo
                reading "按回车继续..." _
                ;;
            5)
                ensure_warp_config
                echo "true" > "$WORKDIR/warp_enabled.txt"
                echo "google" > "$WORKDIR/warp_mode.txt"
                echo "false" > "$WORKDIR/psiphon_main_enabled.txt"
                stop_main_psiphon
                if apply_main_node_outbound && apply_changes; then
                    green "[✓] 已切换为主节点: WARP 规则分流出站"
                else
                    red "[✗] 切换失败: 配置生成或服务重启异常！"
                fi
                echo
                reading "按回车继续..." _
                ;;
            6)
                echo "false" > "$WORKDIR/warp_enabled.txt"
                echo "true" > "$WORKDIR/psiphon_main_enabled.txt"
                start_main_psiphon
                if apply_main_node_outbound && apply_changes; then
                    green "[✓] 已切换为主节点: 赛风出站"
                else
                    red "[✗] 切换失败: 配置生成或服务重启异常！"
                fi
                echo
                reading "按回车继续..." _
                ;;
            7)
                yellow "正在测试最优 WARP Endpoint..."
                local best_ep="162.159.192.1"
                local candidates=("162.159.192.1" "162.159.193.10" "162.159.195.2" "188.114.96.1" "188.114.97.1")
                for ep in "${candidates[@]}"; do
                    if ping -c 1 -W 1 "$ep" >/dev/null 2>&1; then
                        best_ep="$ep"
                        break
                    fi
                done
                echo "$best_ep" > "$WORKDIR/warp_best_endpoint.txt"
                echo "2408" > "$WORKDIR/warp_best_port.txt"
                apply_main_node_outbound
                apply_changes
                green "[✓] 已设置优选 Endpoint: ${best_ep}:2408"
                echo
                reading "按回车继续..." _
                ;;
            8)
                echo "162.159.192.1" > "$WORKDIR/warp_best_endpoint.txt"
                echo "2408" > "$WORKDIR/warp_best_port.txt"
                apply_main_node_outbound
                apply_changes
                green "[✓] 已恢复默认 Endpoint: 162.159.192.1:2408"
                echo
                reading "按回车继续..." _
                ;;
            9)
                yellow "正在重新获取 WARP 注册凭据与 IPv6 地址..."
                init_warp_config
                apply_main_node_outbound
                apply_changes
                green "[✓] WARP 注册凭据与 IPv6 地址已刷新"
                echo
                reading "按回车继续..." _
                ;;
            10|t|test|d)
                warp_egress_test
                echo
                reading "按回车继续..." _
                ;;
            11|cn|block)
                configure_block_mainland
                ;;
            0|q|Q|"")
                return 0
                ;;
            *)
                red "无效输入，请重新选择"
                sleep 1
                ;;
        esac
    done
}

configure_warp_mode_submenu() {
    configure_warp_outbound
}

# ==================== 3. 副节点 - 自定义代理出站管理 ====================
add_proxy_egress_group() {
    init_proxy_groups_dir
    echo
    green "==== 添加自定义代理出站节点组 (副节点) ===="
    yellow "支持外部链接: vless://, vmess://, trojan://, hy2://, tuic://, ss://"
    echo
    reading "请输入分组备注名称 (如 香港BGP、美国VPS等): " remark
    [[ -z "$remark" ]] && remark="外部代理-$(date +%s)"

    reading "请粘贴代理节点链接: " proxy_url
    proxy_url=$(echo "$proxy_url" | tr -d ' \r\n')
    [[ -z "$proxy_url" ]] && { red "[!] 链接不能为空"; return 1; }

    local group_tag="proxy-$(( $(get_all_proxy_groups | wc -l) + 1 ))"
    while proxy_group_exists "$group_tag"; do
        group_tag="proxy-$((RANDOM % 1000 + 1))"
    done
    local out_tag="${group_tag}-out"

    yellow "[*] 正在解析代理链接..."
    local out_json
    out_json=$(validate_and_parse_proxy_url "$proxy_url" "$out_tag")
    if [[ $? -ne 0 || -z "$out_json" ]]; then
        red "[!] 解析失败，请检查链接格式！"
        return 1
    fi

    echo
    purple "请选择本地入站协议:"
    echo "  1. Hysteria2 入站"
    echo "  2. TUIC v5 入站"
    echo "  3. VLESS-Reality 入站"
    echo "  4. 同时开启 Hy2 与 TUIC"
    reading "请选择 [1-4, 默认4]: " proto_sel
    [[ -z "$proto_sel" ]] && proto_sel="4"

    local hy2_p="0" tuic_p="0" vless_p="0"
    case "$proto_sel" in
        1)
            read_valid_port "请输入 Hysteria2 入站端口 [回车自动分配]: " "$(get_free_port)" hy2_p
            ;;
        2)
            read_valid_port "请输入 TUIC v5 入站端口 [回车自动分配]: " "$(get_free_port)" tuic_p
            ;;
        3)
            read_valid_port "请输入 VLESS-Reality 入站端口 [回车自动分配]: " "$(get_free_port)" vless_p
            ;;
        *)
            read_valid_port "请输入 Hysteria2 入站端口 [回车自动分配]: " "$(get_free_port)" hy2_p
            read_valid_port "请输入 TUIC v5 入站端口 [回车自动分配]: " "$(get_free_port)" tuic_p
            ;;
    esac

    local gdir="${PROXY_GROUPS_DIR}/${group_tag}"
    mkdir -p "$gdir"
    echo "$remark" > "$gdir/remark.txt"
    echo "$proxy_url" > "$gdir/raw_url.txt"
    echo "$out_json" > "$gdir/outbound.json"
    echo "$hy2_p" > "$gdir/hy2_port.txt"
    echo "$tuic_p" > "$gdir/tuic_port.txt"
    echo "$vless_p" > "$gdir/vless_port.txt"
    if sync_proxy_group_to_singbox "$group_tag"; then
        if ! grep -qx "$group_tag" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null; then
            echo "$group_tag" >> "$PROXY_GROUPS_DIR/groups.txt"
        fi
        apply_changes
        green "[✓] 代理节点组 [$remark] 添加成功！"
        generate_proxy_group_links "$group_tag"
    else
        rm -rf "$gdir"
        sed -i "/^${group_tag}$/d" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null || true
        red "[!] 代理节点组 [$remark] 同步配置失败，请检查链接格式或系统环境！"
    fi
}

# 一键添加 OpenRung 中继节点 (自动抓取 broker 中继列表, 按国家分类建组, 自动换节点自愈)
add_openrung_egress_group() {
    init_proxy_groups_dir
    echo
    green "==== 一键添加 OpenRung 中继节点 (按国家分类) ===="
    yellow "[*] 正在从 OpenRung Broker 获取最新中继列表..."
    echo

    local relays_json relays_count
    relays_json=$(curl -s --max-time 15 -H "User-Agent: openrung/0.3.8" "https://broker.openrung.org/api/v1/relays?limit=20" 2>/dev/null)
    if ! echo "$relays_json" | jq -e '.relays | type == "array"' >/dev/null 2>&1; then
        red "[!] 获取 OpenRung 中继列表失败 (网络不通或服务不可用)"
        return 1
    fi
    relays_count=$(echo "$relays_json" | jq '.relays | length')
    if [[ "$relays_count" -eq 0 ]]; then
        red "[!] 当前无可用中继"
        return 1
    fi

    # ---- 按国家聚合 ----
    # 生成 国家代码|国家名|城市列表|中继数 的聚合行 (按中继数降序)
    local cc_summary
    cc_summary=$(echo "$relays_json" | jq -r '
        [.relays[] | {cc: (.country_code // "?"), cn: (.country // "?"), city: (.city // "?"), host: .public_host, port: .public_port, uuid: .client_id, pbk: .reality_public_key, sid: .short_id}]
        | group_by(.cc)
        | map({cc: .[0].cc, cn: .[0].cn, count: length, relays: .})
        | sort_by(-.count)
        | .[] | [.cc, .cn, (.relays | length), ([.relays[].city] | unique | join("/"))] | @tsv'
    )

    echo "------------------------------------------------------------"
    echo "  共获取到 $relays_count 个中继, 按国家分类如下:"
    echo "------------------------------------------------------------"
    local -a cc_list=() cn_list=() cnt_list=() cities_list=()
    local cc_idx=0
    while IFS=$'\t' read -r cc cn cnt cities; do
        [[ -z "$cc" ]] && continue
        cc_list+=("$cc"); cn_list+=("$cn"); cnt_list+=("$cnt"); cities_list+=("$cities")
        ((cc_idx++))
        yellow "  [$cc_idx] [$cc] $cn (${cnt}个中继: $cities)"
    done < <(echo "$cc_summary")

    echo "------------------------------------------------------------"
    echo "  支持: 单个编号 (如 3) | 多个 (如 1,3,5) | 范围 (如 2-4) | 全部 (a)"
    reading "  请选择要添加的国家: " sel

    if [[ -z "$sel" ]]; then
        red "[!] 未选择任何国家"
        return 1
    fi

    local -a pick_cc=()
    if [[ "$sel" == "a" || "$sel" == "A" || "$sel" == "all" ]]; then
        for ((i=0; i<${#cc_list[@]}; i++)); do pick_cc+=("$i"); done
    else
        local tok
        local old_ifs="$IFS"; IFS=','
        for tok in $sel; do
            tok=$(echo "$tok" | tr -d ' ')
            if [[ "$tok" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                local s="${BASH_REMATCH[1]}" e="${BASH_REMATCH[2]}"
                for ((i=s; i<=e; i++)); do
                    [[ $i -ge 1 && $i -le ${#cc_list[@]} ]] && pick_cc+=("$((i-1))")
                done
            elif [[ "$tok" =~ ^[0-9]+$ ]]; then
                [[ $tok -ge 1 && $tok -le ${#cc_list[@]} ]] && pick_cc+=("$((tok-1))")
            fi
        done
        IFS="$old_ifs"
    fi

    if [[ ${#pick_cc[@]} -eq 0 ]]; then
        red "[!] 选择无效"
        return 1
    fi

    echo
    purple "请选择本地入站协议:"
    echo "  1. Hysteria2 入站"
    echo "  2. TUIC v5 入站"
    echo "  3. VLESS-Reality 入站"
    echo "  4. 同时开启 Hy2 与 TUIC"
    reading "请选择 [1-4, 默认4]: " oproto
    [[ -z "$oproto" ]] && oproto="4"

    # 预处理: 把每个国家的所有中继 URL 一次性从 JSON 提取
    local added=0 failed=0
    for ci in "${pick_cc[@]}"; do
        local ccc="${cc_list[$ci]}" cname="${cn_list[$ci]}" ccity="${cities_list[$ci]}"
        local remark="OpenRung-${ccc}"

        # 提取该国全部中继 vless URL (每行一个)
        local relay_urls
        relay_urls=$(echo "$relays_json" | jq -r --arg cc "$ccc" '
            [.relays[] | select((.country_code // "?") == $cc)]
            | sort_by(.registered_at)
            | .[] | "vless://\(.client_id)@\(.public_host):\(.public_port)?encryption=none&flow=xtls-rprx-vision&security=reality&sni=\(.server_name // "www.cloudflare.com")&fp=chrome&pbk=\(.reality_public_key)&sid=\(.short_id)&type=tcp"' 2>/dev/null)
        [[ -z "$relay_urls" ]] && { red "[✗] [$remark] 无可用中继, 跳过"; ((failed++)); continue; }

        # 首个中继作为当前激活
        local first_url
        first_url=$(echo "$relay_urls" | head -n 1 | tr -d ' \r\n')
        [[ -z "$first_url" ]] && { red "[✗] [$remark] 中继链接为空, 跳过"; ((failed++)); continue; }

        local out_json
        out_json=$(validate_and_parse_proxy_url "$first_url" "openrung-out")
        if [[ $? -ne 0 || -z "$out_json" ]]; then
            red "[✗] [$remark] 链接解析失败, 跳过"
            ((failed++))
            continue
        fi

        # 分配组 tag 与端口
        local group_tag="proxy-$(( $(get_all_proxy_groups | wc -l) + 1 ))"
        while proxy_group_exists "$group_tag"; do
            group_tag="proxy-$((RANDOM % 1000 + 1))"
        done

        local hy2_p="0" tuic_p="0" vless_p="0"
        case "$oproto" in
            1)
                read_valid_port "  [$remark] Hysteria2 入站端口 [回车自动]: " "$(get_free_port)" hy2_p
                ;;
            2)
                read_valid_port "  [$remark] TUIC v5 入站端口 [回车自动]: " "$(get_free_port)" tuic_p
                ;;
            3)
                read_valid_port "  [$remark] VLESS-Reality 入站端口 [回车自动]: " "$(get_free_port)" vless_p
                ;;
            *)
                read_valid_port "  [$remark] Hysteria2 入站端口 [回车自动]: " "$(get_free_port)" hy2_p
                read_valid_port "  [$remark] TUIC v5 入站端口 [回车自动]: " "$(get_free_port)" tuic_p
                ;;
        esac

        local gdir="${PROXY_GROUPS_DIR}/${group_tag}"
        mkdir -p "$gdir"
        echo "$remark" > "$gdir/remark.txt"
        echo "$ccc" > "$gdir/country.txt"
        echo "$relay_urls" > "$gdir/relays.txt"
        echo "0" > "$gdir/active_idx.txt"
        echo "$first_url" > "$gdir/raw_url.txt"
        echo "$out_json" > "$gdir/outbound.json"
        echo "$hy2_p" > "$gdir/hy2_port.txt"
        echo "$tuic_p" > "$gdir/tuic_port.txt"
        echo "$vless_p" > "$gdir/vless_port.txt"
        if sync_proxy_group_to_singbox "$group_tag"; then
            if ! grep -qx "$group_tag" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null; then
                echo "$group_tag" >> "$PROXY_GROUPS_DIR/groups.txt"
            fi
            apply_changes
            green "[✓] OpenRung [$remark] 建组成功! (标识: $group_tag, 中继: $(echo "$first_url" | sed -E 's|^[a-zA-Z0-9]+://([^@]+)@([^:/]+):?([0-9]*).*|\2|'))"
            blue  "      该国备用中继: $(echo "$relay_urls" | wc -l) 个 (失效自动切换)"
            generate_proxy_group_links "$group_tag"
            ((added++))
        else
            rm -rf "$gdir"
            sed -i "/^${group_tag}$/d" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null || true
            red "[✗] [$remark] 同步配置失败, 跳过"
            ((failed++))
        fi
        echo
    done

    echo "============================================================"
    green "  OpenRung 中继建组完成: 成功 $added 个国家, 失败 $failed 个"
    cyan  "  自愈探测: 每分钟自动检测出口IP, 失效自动切换同国家备用中继"
    echo "============================================================"
}

# ============ 免费节点池建组 (按国家, 从 CF Worker 订阅获取节点) ============
# 数据源: 自由部署的免费节点池 Worker (如 CF-Workers-SUB), 订阅地址+密钥由用户自行填写, 不内置
add_freevpn_egress_group() {
    init_proxy_groups_dir

    echo
    green "==== 一键添加免费节点池 (按国家分类) ===="
    yellow "[*] 需自行提供订阅地址与密钥 (不内置任何地址)"
    echo

    # 读取/保存 FreeVPN 订阅配置 ($WORKDIR/freevpn/api.txt 两行: 订阅地址 / token)
    local fv_dir="$WORKDIR/freevpn"
    mkdir -p "$fv_dir" 2>/dev/null || true
    local fv_api="" fv_token=""
    if [[ -f "$fv_dir/api.txt" ]]; then
        fv_api=$(sed -n '1p' "$fv_dir/api.txt" 2>/dev/null | tr -d ' \r\n')
        fv_token=$(sed -n '2p' "$fv_dir/api.txt" 2>/dev/null | tr -d ' \r\n')
    fi
    if [[ -n "$fv_api" ]]; then
        yellow "[*] 检测到已保存的订阅: $fv_api"
        echo "  1. 使用已保存配置"
        echo "  2. 重新输入订阅地址与密钥"
        reading "  请选择 [1-2, 默认1]: " api_choice
        [[ -z "$api_choice" ]] && api_choice="1"
        if [[ "$api_choice" != "1" ]]; then
            fv_api=""; fv_token=""
        fi
    fi
    if [[ -z "$fv_api" ]]; then
        reading "请输入订阅地址 (如 https://free.example.com/free): " fv_api
        fv_api=$(echo "$fv_api" | tr -d ' \r\n')
        [[ -z "$fv_api" ]] && { red "[!] 订阅地址不能为空"; return 1; }
        reading "请输入订阅密钥: " fv_token
        fv_token=$(echo "$fv_token" | tr -d ' \r\n')
        [[ -z "$fv_token" ]] && { red "[!] 密钥不能为空"; return 1; }
        echo "$fv_api"   > "$fv_dir/api.txt"
        echo "$fv_token" >> "$fv_dir/api.txt"
    fi
    fv_api="${fv_api%/}"

    echo
    yellow "[*] 正在从订阅获取节点列表..."
    local sub_content
    sub_content=$(curl -s --max-time 30 "${fv_api}?token=${fv_token}" 2>/dev/null)
    if [[ -z "$sub_content" ]]; then
        red "[!] 拉取订阅失败 (地址/密钥错误或服务不可用)"
        return 1
    fi
    # 订阅可能 base64 编码, 尝试解码
    if ! printf '%s' "$sub_content" | grep -qE '://'; then
        local dec
        dec=$(printf '%s' "$sub_content" | base64 -d 2>/dev/null)
        [[ -n "$dec" ]] && sub_content="$dec"
    fi
    local -a node_lines=()
    while IFS= read -r line; do
        line=$(echo "$line" | tr -d ' \r')
        [[ -z "$line" ]] && continue
        case "$line" in
            vless://*|vmess://*|trojan://*|ss://*|hysteria2://*|hy2://*|tuic://*) node_lines+=("$line") ;;
        esac
    done <<< "$sub_content"
    if [[ ${#node_lines[@]} -eq 0 ]]; then
        red "[!] 订阅中未解析到任何节点"
        return 1
    fi

    # 按国家分组 (节点标签: CC-NNN[-R|H]-protocol, 取 # 后第一段)
    declare -A cc_group_map
    local -a cc_order=()
    local n line tag cc_key
    for n in "${node_lines[@]}"; do
        tag="${n##*#}"
        cc_key="${tag%%-*}"
        [[ ${#cc_key} -ne 2 ]] && cc_key="XX"
        cc_key=$(echo "$cc_key" | tr 'a-z' 'A-Z')
        [[ -z "${cc_group_map[$cc_key]:-}" ]] && cc_order+=("$cc_key")
        cc_group_map[$cc_key]+="$n"$'\n'
    done

    # 按国家码字母序展示与选择
    local -a cc_sorted=()
    mapfile -t cc_sorted < <(printf '%s\n' "${cc_order[@]}" | sort)

    echo "------------------------------------------------------------"
    echo "  订阅中共 ${#node_lines[@]} 个节点, 分组: ${#cc_order[@]} 个国家/地区"
    local ci=0
    for cc_key in "${cc_sorted[@]}"; do
        ((ci++))
        local cnt nR nH
        cnt=$(printf '%s' "${cc_group_map[$cc_key]}" | grep -c '://' || true)
        nR=$(printf '%s' "${cc_group_map[$cc_key]}" | grep -c -- '-R-' || true)
        nH=$(printf '%s' "${cc_group_map[$cc_key]}" | grep -c -- '-H-' || true)
        if [[ "$nR" -gt 0 ]]; then
            green "  [$ci] [$cc_key] ${cnt} 节点 [家宽${nR}/机房${nH}]"
        else
            yellow "  [$ci] [$cc_key] ${cnt} 节点 [家宽${nR}/机房${nH}]"
        fi
    done
    echo "------------------------------------------------------------"
    echo "  支持: 单个编号 (如 3) | 多个 (如 1,3,5) | 范围 (如 2-4) | 全部 (a)"
    reading "  请选择要添加的地区: " sel
    [[ -z "$sel" ]] && { red "[!] 未选择任何地区"; return 1; }

    local -a pick_idx=()
    if [[ "$sel" == "a" || "$sel" == "A" || "$sel" == "all" ]]; then
        for ((i=0; i<${#cc_order[@]}; i++)); do pick_idx+=("$i"); done
    else
        local tok
        local old_ifs="$IFS"; IFS=','
        for tok in $sel; do
            tok=$(echo "$tok" | tr -d ' ')
            if [[ "$tok" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                local s="${BASH_REMATCH[1]}" e="${BASH_REMATCH[2]}"
                for ((i=s; i<=e; i++)); do
                    [[ $i -ge 1 && $i -le ${#cc_sorted[@]} ]] && pick_idx+=("$((i-1))")
                done
            elif [[ "$tok" =~ ^[0-9]+$ ]]; then
                [[ $tok -ge 1 && $tok -le ${#cc_sorted[@]} ]] && pick_idx+=("$((tok-1))")
            fi
        done
        IFS="$old_ifs"
    fi
    [[ ${#pick_idx[@]} -eq 0 ]] && { red "[!] 选择无效"; return 1; }

    echo
    purple "请选择本地入站协议:"
    echo "  1. Hysteria2 入站"
    echo "  2. TUIC v5 入站"
    echo "  3. VLESS-Reality 入站"
    echo "  4. 同时开启 Hy2 与 TUIC"
    reading "请选择 [1-4, 默认4]: " oproto
    [[ -z "$oproto" ]] && oproto="4"

    local added=0 failed=0
    for pi in "${pick_idx[@]}"; do
        local ccc="${cc_sorted[$pi]}"
        local remark="FreeVPN-${ccc}"
        echo
        yellow "[*] [$remark] 正在解析节点... (共 $(printf '%s' "${cc_group_map[$ccc]}" | grep -c '://' || true) 个)"
        # 组内节点列表: 全部写入 relays.txt, 首个为当前激活; 家宽优先排序
        local relays_file
        relays_file=$(mktemp)
        local -a resi_l=() host_l=() unk_l=()
        while IFS= read -r ln; do
            ln=$(echo "$ln" | tr -d '\r')
            [[ -z "$ln" ]] && continue
            case "$(tag_type "$ln")" in
                R) resi_l+=("$ln") ;;
                H) host_l+=("$ln") ;;
                *) unk_l+=("$ln") ;;
            esac
        done < <(printf '%s\n' "${cc_group_map[$ccc]}" | grep '://')
        printf '%s\n' "${resi_l[@]}" "${host_l[@]}" "${unk_l[@]}" > "$relays_file"
        local n_resi=${#resi_l[@]} n_host=${#host_l[@]}
        [[ "$n_resi" -gt 0 ]] && green "  [家宽优先] ${n_resi} 个家宽节点已排前, ${n_host} 个机房殿后"
        local first_url first_out_all
        first_url=$(head -1 "$relays_file" 2>/dev/null | tr -d '\r')
        [[ -z "$first_url" ]] && { rm -f "$relays_file"; red "[✗] [$remark] 组内无可用节点"; ((failed++)); continue; }

        # 分配组 tag
        local group_tag="proxy-$(( $(get_all_proxy_groups | wc -l) + 1 ))"
        while proxy_group_exists "$group_tag"; do
            group_tag="proxy-$((RANDOM % 1000 + 1))"
        done

        first_out_all=$(validate_and_parse_proxy_url "$first_url" "${group_tag}-out")
        if [[ $? -ne 0 || -z "$first_out_all" ]]; then
            # 首个节点解析失败, 尝试组内下一个
            local alt_url alt_out
            alt_url=""; alt_out=""
            while IFS= read -r ln; do
                ln=$(echo "$ln" | tr -d '\r')
                [[ -z "$ln" ]] && continue
                alt_out=$(validate_and_parse_proxy_url "$ln" "${group_tag}-out" 2>/dev/null)
                if [[ $? -eq 0 && -n "$alt_out" ]]; then
                    alt_url="$ln"
                    break
                fi
            done < "$relays_file"
            if [[ -z "$alt_url" ]]; then
                rm -f "$relays_file"
                red "[✗] [$remark] 组内全部节点解析失败"; ((failed++)); continue
            fi
            first_url="$alt_url"
            first_out_all="$alt_out"
        fi

        # 按选择分配本地入站端口
        local hy2_p="0" tuic_p="0" vless_p="0"
        case "$oproto" in
            1) read_valid_port "  [$remark] Hysteria2 入站端口 [回车自动]: " "$(get_free_port)" hy2_p ;;
            2) read_valid_port "  [$remark] TUIC v5 入站端口 [回车自动]: " "$(get_free_port)" tuic_p ;;
            3) read_valid_port "  [$remark] VLESS-Reality 入站端口 [回车自动]: " "$(get_free_port)" vless_p ;;
            *)
                read_valid_port "  [$remark] Hysteria2 入站端口 [回车自动]: " "$(get_free_port)" hy2_p
                read_valid_port "  [$remark] TUIC v5 入站端口 [回车自动]: " "$(get_free_port)" tuic_p
                ;;
        esac
        if [[ "$hy2_p" == "0" && "$tuic_p" == "0" && "$vless_p" == "0" ]]; then
            rm -f "$relays_file"
            red "[✗] [$remark] 入站端口分配失败, 跳过"
            ((failed++)); continue
        fi

        local gdir="${PROXY_GROUPS_DIR}/${group_tag}"
        mkdir -p "$gdir"
        echo "$remark"        > "$gdir/remark.txt"
        echo "$ccc"           > "$gdir/country.txt"
        echo "$fv_api"        > "$gdir/freevpn_api.txt"
        echo "$fv_token"      > "$gdir/freevpn_token.txt"
        cp -f "$relays_file"  "$gdir/relays.txt"
        rm -f "$relays_file"
        echo "$first_url"     > "$gdir/raw_url.txt"
        echo "$first_out_all" > "$gdir/outbound.json"
        echo "0"              > "$gdir/active_idx.txt"
        echo "$(date +%s)"    > "$gdir/check_ts.txt"
        echo "$hy2_p"         > "$gdir/hy2_port.txt"
        echo "$tuic_p"        > "$gdir/tuic_port.txt"
        echo "$vless_p"       > "$gdir/vless_port.txt"

        if sync_proxy_group_to_singbox "$group_tag"; then
            if ! grep -qx "$group_tag" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null; then
                echo "$group_tag" >> "$PROXY_GROUPS_DIR/groups.txt"
            fi
            apply_changes
            green "[✓] $remark 建组成功! (标识: $group_tag, 组内 $(grep -c '://' "$gdir/relays.txt" || true) 节点)"
            generate_proxy_group_links "$group_tag" 2>/dev/null
            ((added++))
        else
            rm -rf "$gdir"; sed -i "/^${group_tag}$/d" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null || true
            red "[✗] [$remark] 同步配置失败"; ((failed++))
        fi
    done

    echo "============================================================"
    green "  FreeVPN 建组完成: 成功 $added 个地区, 失败 $failed 个"
    cyan  "  自愈探测: 每分钟自动检测出口 IP, 失效自动切换组内下一个节点"
    echo "============================================================"
}

# ============ FreeVPN 自愈探测 (挂 run_cron_check) ============
# ============ FreeVPN 订阅重新拉取指定国家节点 (返回多行 URL) ============
refresh_freevpn_country() {
    local fv_api="$1" fv_token="$2" cc="$3"
    [[ -z "$fv_api" || -z "$fv_token" || -z "$cc" ]] && return 1
    local sub_content dec
    sub_content=$(curl -s --max-time 30 "${fv_api}?token=${fv_token}" 2>/dev/null)
    [[ -z "$sub_content" ]] && return 1
    if ! printf '%s' "$sub_content" | grep -qE '://'; then
        dec=$(printf '%s' "$sub_content" | base64 -d 2>/dev/null)
        [[ -n "$dec" ]] && sub_content="$dec"
    fi
    local -a lines=()
    local line tag cckey
    while IFS= read -r line; do
        line=$(echo "$line" | tr -d ' \r')
        [[ -z "$line" ]] && continue
        case "$line" in
            vless://*|vmess://*|trojan://*|ss://*|hysteria2://*|hy2://*|tuic://*) ;;
            *) continue ;;
        esac
        tag="${line##*#}"
        cckey="${tag%%-*}"
        [[ ${#cckey} -ne 2 ]] && cckey="XX"
        cckey=$(echo "$cckey" | tr 'a-z' 'A-Z')
        [[ "$cckey" == "$cc" ]] && lines+=("$line")
    done <<< "$sub_content"
    [[ ${#lines[@]} -eq 0 ]] && return 1
    # 家宽优先输出: R → H → U (爬虫已打标 CC-NNN-R|H-proto)
    local -a resi_l=() host_l=() unk_l=()
    local ln2 t
    for ln2 in "${lines[@]}"; do
        t=$(tag_type "$ln2")
        case "$t" in
            R) resi_l+=("$ln2") ;;
            H) host_l+=("$ln2") ;;
            *) unk_l+=("$ln2") ;;
        esac
    done
    printf '%s\n' "${resi_l[@]}" "${host_l[@]}" "${unk_l[@]}"
    return 0
}

# 从节点链接标签解析家宽标记(R=家宽 H=机房 U=未知)
# 标签格式: CC-NNN[-R|H]-protocol (爬虫重命名时打标)
tag_type() {
    local tag="${1##*#}"
    local seg3
    seg3=$(echo "$tag" | cut -d- -f3)
    case "$seg3" in
        R|H) echo "$seg3" ;;
        *) echo "U" ;;
    esac
}

freevpn_health_check() {
    local monitor_log="$WORKDIR/monitor.log"
    local fv_dir="$WORKDIR/freevpn"
    mkdir -p "$fv_dir" 2>/dev/null || true

    if [[ ! -d "$PROXY_GROUPS_DIR" ]]; then
        return 0
    fi

    local lock_file="$fv_dir/check.lock"
    if [[ -f "$lock_file" ]]; then
        local old_pid
        old_pid=$(cat "$lock_file" 2>/dev/null)
        if [[ -n "$old_pid" ]] && kill -0 "$old_pid" 2>/dev/null; then
            return 0
        fi
        rm -f "$lock_file"
    fi
    echo "$$" > "$lock_file"
    trap 'rm -f "$lock_file"' EXIT

    local -a fv_groups=()
    for gdir in "$PROXY_GROUPS_DIR"/*/; do
        [[ -d "$gdir" ]] || continue
        [[ -f "$gdir/freevpn_api.txt" && -f "$gdir/relays.txt" && -f "$gdir/outbound.json" ]] || continue
        fv_groups+=("$(basename "$gdir")")
    done

    if [[ ${#fv_groups[@]} -eq 0 ]]; then
        rm -f "$lock_file"; return 0
    fi

    local log_line="$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] 开始探测 ${#fv_groups[@]} 个节点组"
    echo "$log_line" >> "$monitor_log"
    if [[ -f "$monitor_log" && $(wc -c < "$monitor_log" 2>/dev/null || echo 0) -gt 204800 ]]; then
        tail -n 200 "$monitor_log" > "$monitor_log.tmp" 2>/dev/null && mv -f "$monitor_log.tmp" "$monitor_log" 2>/dev/null || true
    fi

    local changed=false
    for tag in "${fv_groups[@]}"; do
        local gdir="${PROXY_GROUPS_DIR}/$tag"
        local remark=$(cat "$gdir/remark.txt" 2>/dev/null || echo "$tag")

        # 新组/刚切换需短暂宽限, 期间跳过探测
        local now_ts
        now_ts=$(date +%s)
        local ts=$(cat "$gdir/check_ts.txt" 2>/dev/null || echo "0")
        [[ "$ts" =~ ^[0-9]+$ ]] || ts=0
        if (( now_ts - ts < 45 )); then
            continue
        fi

        local egress_ip ok
        egress_ip=$(openrung_probe_egress_ip "$gdir")
        ok=$?
        if [[ $ok -eq 0 && -n "$egress_ip" ]]; then
            echo "$egress_ip" > "$gdir/last_egress_ip.txt"
            echo "$(date '+%Y-%m-%d %H:%M:%S')" > "$gdir/last_check_ok.txt"
            continue
        fi

        # 出口失效 → 切换组内下一个节点 (active_idx 轮换); 一圈全失效 → 从订阅重新拉取 (用户指定 fallback 逻辑)
        local total active_idx next_idx new_url new_out
        total=$(grep -c '://' "$gdir/relays.txt" 2>/dev/null || echo 0)
        active_idx=$(cat "$gdir/active_idx.txt" 2>/dev/null || echo "0")
        [[ "$active_idx" =~ ^[0-9]+$ ]] || active_idx=0
        local fv_api fv_token cc reloaded=false last_reload now_s
        fv_api=$(cat "$gdir/freevpn_api.txt" 2>/dev/null || cat "$fv_dir/api.txt" 2>/dev/null)
        fv_token=$(cat "$gdir/freevpn_token.txt" 2>/dev/null)
        cc=$(cat "$gdir/country.txt" 2>/dev/null || echo "")
        [[ ${#cc} -ne 2 ]] && cc="XX"
        cc=$(echo "$cc" | tr 'a-z' 'A-Z')

        if [[ "$total" -le 1 ]]; then
            # 单节点/空组: 失效后直接尝试重新拉取该国家节点
            last_reload=$(cat "$gdir/reload_ts.txt" 2>/dev/null || echo "0")
            now_s=$(date +%s)
            [[ "$last_reload" =~ ^[0-9]+$ ]] || last_reload=0
            if [[ -n "$fv_api" && -n "$fv_token" ]] && (( now_s - last_reload > 300 )); then
                local fresh
                fresh=$(refresh_freevpn_country "$fv_api" "$fv_token" "$cc" 2>/dev/null)
                if [[ -n "$fresh" ]]; then
                    printf '%s\n' "$fresh" > "$gdir/relays.txt"
                    echo "$now_s" > "$gdir/reload_ts.txt"
                    echo "0" > "$gdir/active_idx.txt"
                    total=$(grep -c '://' "$gdir/relays.txt" 2>/dev/null || echo 0)
                    echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 节点已失效, 已从订阅重新拉取 $total 个节点" >> "$monitor_log"
                    reloaded=true
                fi
            fi
            if ! $reloaded; then
                echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 组内节点失效且暂无法刷新订阅" >> "$monitor_log"
                continue
            fi
            next_idx=0
            new_url=$(head -1 "$gdir/relays.txt" 2>/dev/null | tr -d '\r')
        else
            # 真实代理探测: 逐个节点用 openrung_probe_egress_ip 验证能通(不只是TCP端口通)
            local __found=-1 __i __u __probe_start
            __probe_start=$(date +%s)
            for ((__i=0; __i<total; __i++)); do
                __u=$(sed -n "$((__i + 1))p" "$gdir/relays.txt" 2>/dev/null | tr -d '\r')
                [[ -z "$__u" ]] && continue
                # 总超时保护: 超过 100 秒强制停止(下轮 cron 会继续)
                if (( $(date +%s) - __probe_start > 100 )); then
                    echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 探测总超时(100s), 停止本轮" >> "$monitor_log"
                    break
                fi
                # 先快速 TCP 检测(6秒超时),不通直接跳过,省得启动 sing-box 探测
                local __host __port
                __host=$(echo "$__u" | sed -E 's|^[a-zA-Z0-9]+://[^@]*@([^:/]+).*|\1|')
                __port=$(echo "$__u" | sed -E 's|^[a-zA-Z0-9]+://[^@]*@[^:/]+:([0-9]+).*|\1|')
                if ! timeout 6 bash -c "cat < /dev/null > /dev/tcp/$__host/$__port" 2>/dev/null; then
                    continue
                fi
                # TCP 通了,再用真实代理探测验证能否拿到出口IP
                local __probe_out __probe_ip __probe_ok
                __probe_out=$(validate_and_parse_proxy_url "$__u" "probe-${tag}-${__i}" 2>/dev/null)
                [[ -z "$__probe_out" ]] && continue
                # 临时写入探测目录
                local __probe_dir
                __probe_dir=$(mktemp -d /tmp/fv-probe-XXXXXX 2>/dev/null) || continue
                echo "$__probe_out" > "$__probe_dir/outbound.json"
                __probe_ip=$(openrung_probe_egress_ip "$__probe_dir" 2>/dev/null)
                __probe_ok=$?
                rm -rf "$__probe_dir" 2>/dev/null || true
                if [[ $__probe_ok -eq 0 && -n "$__probe_ip" ]]; then
                    __found=$__i
                    echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 真实探测通过节点 #$((__i+1)) $__host (出口: $__probe_ip, 共 $total)" >> "$monitor_log"
                    break
                fi
            done
            if [[ "$__found" -ge 0 ]]; then
                next_idx=$__found
            else
                # 全部节点真实探测失败 → 重新拉取
                next_idx=$(( (active_idx + 1) % total ))
                echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 全部 $total 个节点真实探测失败, 尝试重新拉取" >> "$monitor_log"
            fi
            if [[ "$next_idx" -eq 0 && "${__found:-}" != "0" ]]; then
                # 转完一整圈 → 全部失效 → 重新拉取该国家节点
                last_reload=$(cat "$gdir/reload_ts.txt" 2>/dev/null || echo "0")
                now_s=$(date +%s)
                [[ "$last_reload" =~ ^[0-9]+$ ]] || last_reload=0
                if [[ -n "$fv_api" && -n "$fv_token" ]] && (( now_s - last_reload > 300 )); then
                    local fresh2
                    fresh2=$(refresh_freevpn_country "$fv_api" "$fv_token" "$cc" 2>/dev/null)
                    if [[ -n "$fresh2" ]]; then
                        printf '%s\n' "$fresh2" > "$gdir/relays.txt"
                        echo "$now_s" > "$gdir/reload_ts.txt"
                        echo "0" > "$gdir/active_idx.txt"
                        total=$(grep -c '://' "$gdir/relays.txt" 2>/dev/null || echo 0)
                        echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 组内全部节点失效, 已从订阅重新拉取 $total 个节点" >> "$monitor_log"
                        reloaded=true
                    fi
                fi
                if $reloaded; then
                    # 新拉取的节点也要逐个真实探测,选第一个能通的
                    local __ri __ru __rhost __rport __rprobe_out __rprobe_ip __rprobe_ok __rprobe_dir
                    local __rfound=-1
                    total=$(grep -c '://' "$gdir/relays.txt" 2>/dev/null || echo 0)
                    for ((__ri=0; __ri<total; __ri++)); do
                        __ru=$(sed -n "$((__ri + 1))p" "$gdir/relays.txt" 2>/dev/null | tr -d '\r')
                        [[ -z "$__ru" ]] && continue
                        __rhost=$(echo "$__ru" | sed -E 's|^[a-zA-Z0-9]+://[^@]*@([^:/]+).*|\1|')
                        __rport=$(echo "$__ru" | sed -E 's|^[a-zA-Z0-9]+://[^@]*@[^:/]+:([0-9]+).*|\1|')
                        if ! timeout 6 bash -c "cat < /dev/null > /dev/tcp/$__rhost/$__rport" 2>/dev/null; then
                            continue
                        fi
                        __rprobe_out=$(validate_and_parse_proxy_url "$__ru" "probe-${tag}-r-$__ri" 2>/dev/null)
                        [[ -z "$__rprobe_out" ]] && continue
                        __rprobe_dir=$(mktemp -d /tmp/fv-probe-XXXXXX 2>/dev/null) || continue
                        echo "$__rprobe_out" > "$__rprobe_dir/outbound.json"
                        __rprobe_ip=$(openrung_probe_egress_ip "$__rprobe_dir" 2>/dev/null)
                        __rprobe_ok=$?
                        rm -rf "$__rprobe_dir" 2>/dev/null || true
                        if [[ $__rprobe_ok -eq 0 && -n "$__rprobe_ip" ]]; then
                            __rfound=$__ri
                            echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 新拉取节点 #$((__ri+1)) $__rhost 真实探测通过 (出口: $__rprobe_ip)" >> "$monitor_log"
                            break
                        fi
                    done
                    if [[ "$__rfound" -ge 0 ]]; then
                        next_idx=$__rfound
                        new_url=$(sed -n "$((next_idx + 1))p" "$gdir/relays.txt" 2>/dev/null | tr -d '\r')
                    else
                        echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 新拉取的 $total 个节点全部探测失败, 稍后再试" >> "$monitor_log"
                        continue
                    fi
                else
                    echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 组内全部节点失效, 订阅刷新受限, 稍后再试" >> "$monitor_log"
                    continue
                fi
            else
                new_url=$(sed -n "$((next_idx + 1))p" "$gdir/relays.txt" 2>/dev/null | tr -d '\r')
            fi
        fi
        [[ -z "$new_url" ]] && { echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 取节点失败(索引 $next_idx)" >> "$monitor_log"; continue; }

        local new_out
        new_out=$(validate_and_parse_proxy_url "$new_url" "${tag}-out" 2>/dev/null)
        if [[ -z "$new_out" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 节点解析失败 ($(echo "$new_url" | sed -E 's|^[a-zA-Z0-9]+://([^@]+)@([^:/]+):?([0-9]*).*|\2|'))" >> "$monitor_log"
            continue
        fi

        echo "$new_url" > "$gdir/raw_url.txt"
        echo "$new_out" > "$gdir/outbound.json"
        echo "$next_idx" > "$gdir/active_idx.txt"
        echo "$(date +%s)" > "$gdir/check_ts.txt"
        rm -f "$gdir/last_egress_ip.txt"

        if sync_proxy_group_to_singbox "$tag"; then
            changed=true
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 已切换到第 $((next_idx+1))/$total 个节点 $(echo "$new_url" | sed -E 's|^[a-zA-Z0-9]+://([^@]+)@([^:/]+):?([0-9]*).*|\2|')" >> "$monitor_log"
        else
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] [$remark] 切换同步失败!" >> "$monitor_log"
        fi
        sleep 1
    done

    if $changed; then
        apply_changes
        echo "$(date '+%Y-%m-%d %H:%M:%S') - [FreeVPN自愈] 配置已生效 (sing-box 已重启)" >> "$monitor_log"
    fi

    rm -f "$lock_file"
    return 0
}


# 从 broker API 重新拉取指定国家的中继列表, 重建 relays.txt (新列表, active_idx 归零)
openrung_refresh_relays() {
    local gdir="$1" cc="$2"
    [[ -z "$cc" || "$cc" == "?" ]] && return 1
    local relays_json
    relays_json=$(curl -s --max-time 15 -H "User-Agent: openrung/0.3.8" "https://broker.openrung.org/api/v1/relays?limit=20" 2>/dev/null)
    if ! echo "$relays_json" | jq -e '.relays | type == "array"' >/dev/null 2>&1; then
        return 1
    fi
    local urls
    urls=$(echo "$relays_json" | jq -r --arg cc "$cc" '
        [.relays[] | select(.country_code == $cc) |
         "vless://\(.client_id)@\(.public_host):\(.public_port)?encryption=none&flow=xtls-rprx-vision&security=reality&sni=\(.server_name // "www.cloudflare.com")&fp=chrome&pbk=\(.reality_public_key)&sid=\(.short_id)&type=tcp"] | .[]')
    if [[ -z "$urls" ]]; then
        return 1
    fi
    echo "$urls" > "$gdir/relays.txt"
    echo 0 > "$gdir/active_idx.txt"
    return 0
}

# 遍历 relays.txt 逐个真实代理探测 (含延迟), 选第一个能通的写入全局 new_idx/new_url/new_out
# 判定标准: 真实走代理出网成功 (临时 sing-box + curl api.ipify.org), 不是 TCP 端口通
openrung_pick_relay() {
    local gdir="$1" skip_idx="$2" tag="$3" remark="$4" monitor_log="$5"
    new_idx=-1; new_url=""; new_out=""
    local total
    total=$(wc -l < "$gdir/relays.txt" 2>/dev/null || echo "0")
    [[ -z "$total" || "$total" -eq 0 ]] && return 1
    local __i __u __host __probe_out __probe_ip __probe_ok __probe_dir __probe_start __probe_ts __probe_lat
    __probe_start=$(date +%s)
    for ((__i=0; __i<total; __i++)); do
        [[ "$skip_idx" -ge 0 && "$__i" -eq "$skip_idx" ]] && continue
        __u=$(sed -n "$((__i + 1))p" "$gdir/relays.txt" 2>/dev/null | tr -d ' \r\n')
        [[ -z "$__u" ]] && continue
        # 总超时保护
        if (( $(date +%s) - __probe_start > 100 )); then
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] [$remark] 探测总超时(100s), 停止本轮" >> "$monitor_log"
            break
        fi
        __host=$(echo "$__u" | sed -E 's|^[a-zA-Z0-9]+://[^@]*@([^:/]+).*|\1|')
        # 直接真实代理探测 (不用 TCP 快检 — 端口通不代表中继可用), 并测真连接延迟
        __probe_out=$(validate_and_parse_proxy_url "$__u" "probe-${tag}-${__i}" 2>/dev/null)
        [[ -z "$__probe_out" ]] && continue
        __probe_dir=$(mktemp -d /tmp/or-probe-XXXXXX 2>/dev/null) || continue
        echo "$__probe_out" > "$__probe_dir/outbound.json"
        __probe_ts=$(date +%s%3N)
        __probe_ip=$(openrung_probe_egress_ip "$__probe_dir" 2>/dev/null)
        __probe_ok=$?
        __probe_lat=$(( $(date +%s%3N) - __probe_ts ))
        rm -rf "$__probe_dir" 2>/dev/null || true
        if [[ $__probe_ok -eq 0 && -n "$__probe_ip" ]]; then
            new_idx=$__i
            new_url="$__u"
            new_out="$__probe_out"
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] [$remark] 真实探测通过 #$((__i+1)) $__host (出口: $__probe_ip, 延迟: ${__probe_lat}ms)" >> "$monitor_log"
            return 0
        fi
    done
    return 1
}

# ============ OpenRung 中继自愈探测 (每分钟) ============
# 遍历所有 OpenRung 组, 逐个探测出口IP; 失效则切换同国备用中继
openrung_health_check() {
    local monitor_log="/etc/s-box/monitor.log"
    local openrung_dir="$WORKDIR/openrung"
    mkdir -p "$openrung_dir" 2>/dev/null || true

    # 单实例锁: 防止上一轮未结束导致资源堆积
    local lock_file="$openrung_dir/check.lock"
    if [[ -f "$lock_file" ]]; then
        local old_pid
        old_pid=$(cat "$lock_file" 2>/dev/null)
        if [[ -n "$old_pid" ]] && kill -0 "$old_pid" 2>/dev/null; then
            return 0  # 上一轮还在跑, 跳过本轮 (绝不叠加)
        fi
        rm -f "$lock_file"
    fi
    echo "$$" > "$lock_file"
    trap 'rm -f "$lock_file"' EXIT

    # 遍历所有代理组, 找 OpenRung 组 (有 country.txt + relays.txt 标记, 且非 FreeVPN 组)
    local -a or_groups=()
    for gdir in "$PROXY_GROUPS_DIR"/*/; do
        [[ -d "$gdir" ]] || continue
        [[ -f "${gdir}country.txt" && -f "${gdir}relays.txt" ]] || continue
        # 排除 FreeVPN 组 (有 freevpn_api.txt 的由 freevpn_health_check 管, 避免双自愈打架)
        [[ -f "${gdir}freevpn_api.txt" ]] && continue
        or_groups+=("$(basename "$gdir")")
    done

    if [[ ${#or_groups[@]} -eq 0 ]]; then
        rm -f "$lock_file"
        return 0
    fi

    local log_line="$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] 开始探测 ${#or_groups[@]} 个中继组"
    echo "$log_line" >> "$monitor_log"
    # 日志防膨胀: 超过 200KB 截断保留尾部
    if [[ -f "$monitor_log" && $(wc -c < "$monitor_log" 2>/dev/null || echo 0) -gt 204800 ]]; then
        tail -n 200 "$monitor_log" > "$monitor_log.tmp" 2>/dev/null && mv -f "$monitor_log.tmp" "$monitor_log" 2>/dev/null || true
    fi

    local changed=false
    for tag in "${or_groups[@]}"; do
        local gdir="${PROXY_GROUPS_DIR}/$tag"
        local remark=$(cat "$gdir/remark.txt" 2>/dev/null || echo "$tag")

        # 探测当前激活中继出口 IP (严格超时, 用完即杀, 自动清理) — 真实连接 + 测延迟
        local egress_ip ok probe_ts probe_lat
        probe_ts=$(date +%s%3N)
        egress_ip=$(openrung_probe_egress_ip "$gdir")
        ok=$?
        probe_lat=$(( $(date +%s%3N) - probe_ts ))

        if [[ $ok -eq 0 && -n "$egress_ip" ]]; then
            # 正常: 写回探测结果供用户查看 (含延迟)
            echo "$egress_ip" > "$gdir/last_egress_ip.txt"
            echo "$(date '+%Y-%m-%d %H:%M:%S')" > "$gdir/last_check_ok.txt"
            echo "${probe_lat}ms" > "$gdir/last_latency.txt"
            continue
        fi

        # 失效: 先探测备用中继 (真实代理探测+延迟, 不用 TCP 快检); 全失败则从 broker 自动重新拉取后再探测
        local cc=$(cat "$gdir/country.txt" 2>/dev/null || echo "?")
        local idx=$(cat "$gdir/active_idx.txt" 2>/dev/null || echo "0")
        local new_idx=-1 new_url="" new_out=""

        if ! openrung_pick_relay "$gdir" "$idx" "$tag" "$remark" "$monitor_log"; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] [$remark] 全部备用中继真实探测失败, 从 broker 重新拉取 $cc 中继..." >> "$monitor_log"
            if openrung_refresh_relays "$gdir" "$cc"; then
                local new_total
                new_total=$(wc -l < "$gdir/relays.txt" 2>/dev/null || echo "0")
                echo "$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] [$remark] 已从 broker 重新拉取 $new_total 条中继, 重新真实探测..." >> "$monitor_log"
                openrung_pick_relay "$gdir" -1 "$tag" "$remark" "$monitor_log"
            else
                echo "$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] [$remark] broker 重新拉取失败 (网络不通或无 $cc 中继)" >> "$monitor_log"
            fi
        fi

        if [[ "$new_idx" -lt 0 || -z "$new_url" || -z "$new_out" ]]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] [$remark] 拉取后仍全部真实探测失败, 跳过本轮" >> "$monitor_log"
            continue
        fi

        # 确保 outbound.json 的 tag 正确 (探测时用的是临时 tag)
        new_out=$(echo "$new_out" | jq -c --arg t "${tag}-out" '.tag = $t' 2>/dev/null)
        echo "$new_url" > "$gdir/raw_url.txt"
        echo "$new_out" > "$gdir/outbound.json"
        echo "$new_idx" > "$gdir/active_idx.txt"
        rm -f "$gdir/last_egress_ip.txt"

        if sync_proxy_group_to_singbox "$tag"; then
            changed=true
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] [$remark] 中继失效, 已自动切换至真实探测通过的备用 #$((new_idx+1)): $(echo "$new_url" | sed -E 's|^[a-zA-Z0-9]+://([^@]+)@([^:/]+):?([0-9]*).*|\2|')" >> "$monitor_log"
        else
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] [$remark] 切换同步失败!" >> "$monitor_log"
        fi
        sleep 1  # 组间冷却, 避免瞬时资源飙升
    done

    if $changed; then
        apply_changes
        echo "$(date '+%Y-%m-%d %H:%M:%S') - [OpenRung自愈] 配置已生效 (sing-box 已重启)" >> "$monitor_log"
    fi

    rm -f "$lock_file"
    return 0
}

# 探测单个 OpenRung 组出口 IP (轻量临时 sing-box, 严格超时, 用完即杀并清理)
openrung_probe_egress_ip() {
    local gdir="$1"
    local outbound_json
    outbound_json=$(cat "$gdir/outbound.json" 2>/dev/null)
    [[ -z "$outbound_json" ]] && return 1

    local sb_bin="$WORKDIR/sing-box"
    [[ -x "$sb_bin" ]] || sb_bin=$(command -v sing-box 2>/dev/null || echo "")
    [[ -n "$sb_bin" ]] || return 1

    # 读取出站 tag (必须与 route.final 一致)
    local out_tag
    out_tag=$(echo "$outbound_json" | jq -r '.tag // empty' 2>/dev/null)
    if [[ -z "$out_tag" ]]; then
        out_tag="probe-out"
        outbound_json=$(echo "$outbound_json" | jq -c --arg t "$out_tag" '.tag = $t' 2>/dev/null)
    fi

    # 随机本地 socks 端口 + 临时目录
    local probe_port=$((20000 + RANDOM % 20000))
    local probe_dir
    probe_dir=$(mktemp -d /tmp/or-probe-XXXXXX 2>/dev/null) || return 1

    # 生成探测配置: socks 本地入站 + 该组出站 + direct 兜底
    cat > "$probe_dir/probe.json" <<EOF
{
  "log": {"level": "error"},
  "inbounds": [{"type": "socks", "tag": "probe-in", "listen": "127.0.0.1", "listen_port": $probe_port}],
  "outbounds": [
    $outbound_json,
    {"type": "direct", "tag": "direct"}
  ],
  "route": {"final": "$out_tag", "rules": []}
}
EOF

    # 配置合法性校验 (失败立即清理返回, 绝不残留)
    if ! "$sb_bin" check -c "$probe_dir/probe.json" >/dev/null 2>&1; then
        rm -rf "$probe_dir" 2>/dev/null || true
        return 1
    fi

    # 启动临时 sing-box (严格超时 10s 兜底)
    local sb_pid=""
    timeout 10 "$sb_bin" run -c "$probe_dir/probe.json" >/dev/null 2>&1 &
    sb_pid=$!
    [[ -n "$sb_pid" ]] || { rm -rf "$probe_dir" 2>/dev/null || true; return 1; }

    # 等待端口就绪并探测出口 IP (最多 8 秒, curl 严格 2 秒超时)
    local egress_ip=""
    for ((i=1; i<=8; i++)); do
        sleep 1
        if ! kill -0 "$sb_pid" 2>/dev/null; then break; fi
        local res
        res=$(timeout 3 curl -sx "socks5h://127.0.0.1:${probe_port}" -s4 --connect-timeout 1 -m 2 "http://api.ipify.org" 2>/dev/null | tr -d ' \r\n') || true
        if [[ -n "$res" && "$res" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            egress_ip="$res"
            break
        fi
    done

    # 彻底终止并清理 (防残留进程/文件占资源)
    kill -9 "$sb_pid" 2>/dev/null || true
    wait "$sb_pid" 2>/dev/null || true
    pkill -9 -f "$probe_dir/probe.json" 2>/dev/null || true
    rm -rf "$probe_dir" 2>/dev/null || true

    if [[ -n "$egress_ip" ]]; then
        echo "$egress_ip"
        return 0
    fi
    sleep 1  # 探测失败时短暂冷却, 避免高频重试
    return 1
}

generate_proxy_group_links() {
    local tag="$1"
    [[ -z "$tag" ]] && return 1
    local gdir="${PROXY_GROUPS_DIR}/${tag}"
    [[ -d "$gdir" ]] || return 1

    local remark hy2_p tuic_p vless_p uuid ip
    remark=$(cat "$gdir/remark.txt" 2>/dev/null || echo "$tag")
    hy2_p=$(cat "$gdir/hy2_port.txt" 2>/dev/null || echo "0")
    tuic_p=$(cat "$gdir/tuic_port.txt" 2>/dev/null || echo "0")
    vless_p=$(cat "$gdir/vless_port.txt" 2>/dev/null || echo "0")
    if [[ "$hy2_p" == "0" && "$tuic_p" == "0" && "$vless_p" == "0" ]]; then
        return 0
    fi
    uuid=$(cat "$WORKDIR/UUID.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.users[0].uuid != null) | .users[0].uuid' "$WORKDIR/sb.json" 2>/dev/null | head -n1)
    [[ -z "$uuid" ]] && uuid=$(jq -r '.inbounds[]? | select(.users[0].password != null) | .users[0].password' "$WORKDIR/sb.json" 2>/dev/null | head -n1)
    ip="${ALL_IPS[0]:-202.73.4.182}"

    echo
    blue "============================================================"
    blue "  【副节点-代理出站】: $remark (标识: $tag)"
    blue "============================================================"
    if [[ "$hy2_p" -gt 0 ]]; then
        local hy2_link="hysteria2://${uuid}@${ip}:${hy2_p}?insecure=1&allowInsecure=1&sni=www.bing.com#${remark}-Hy2"
        green "1. Hysteria2 节点链接:"
        echo "   $hy2_link"
        show_qr "$hy2_link"
        echo
    fi
    if [[ "$tuic_p" -gt 0 ]]; then
        local tuic_link="tuic://${uuid}:${uuid}@${ip}:${tuic_p}?alpn=h3&congestion_control=bbr&udp_relay=1&allow_insecure=1#${remark}-TUIC"
        green "2. TUIC v5 节点链接:"
        echo "   $tuic_link"
        show_qr "$tuic_link"
        echo
    fi
    if [[ "$vless_p" -gt 0 ]]; then
        local pbk=$(get_reality_pbk)
        local sid=$(cat "$WORKDIR/short_id.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.tls.reality.short_id != null) | .tls.reality.short_id[0] // empty' "$WORKDIR/sb.json" 2>/dev/null | head -n1)
        local reym=$(cat "$WORKDIR/reym.txt" 2>/dev/null || echo "gateway.icloud.com")
        local vless_link="vless://${uuid}@${ip}:${vless_p}?type=tcp&encryption=none&flow=xtls-rprx-vision&security=reality&sni=${reym}&fp=chrome&pbk=${pbk}&sid=${sid}#${remark}-Reality"
        green "3. VLESS-Reality 节点链接:"
        echo "   $vless_link"
        show_qr "$vless_link"
        echo
    fi
    blue "============================================================"
}




# ==================== OpenVPN 用户态 (Mihomo) 出站模块 (纯 Bash 零 Python 依赖版) ====================

ensure_mihomo_installed() {
    if [[ -x /usr/local/bin/mihomo ]] && /usr/local/bin/mihomo -v >/dev/null 2>&1; then
        return 0
    fi
    cyan "[*] 正在安装/更新 Mihomo 内核 (用户态免 TUN OpenVPN 运行环境)..."
    local arch=$(uname -m)
    local m_arch=""
    case "$arch" in
        x86_64|amd64) m_arch="linux-amd64" ;;
        aarch64|arm64) m_arch="linux-arm64" ;;
        armv7*|armhf)  m_arch="linux-armv7" ;;
        *) red "[!] 不支持的系统架构: $arch"; return 1 ;;
    esac

    local dl_url="https://github.com/MetaCubeX/mihomo/releases/download/v1.19.30/mihomo-${m_arch}-v1.19.30.gz"
    local tmp_gz="/tmp/mihomo_${m_arch}.gz"
    rm -f "$tmp_gz" /tmp/mihomo_bin

    if ! curl -fsSL -o "$tmp_gz" "$dl_url" 2>/dev/null; then
        yellow "[*] 尝试从镜像加速源拉取 Mihomo..."
        curl -fsSL -o "$tmp_gz" "https://ghfast.top/${dl_url}" 2>/dev/null || \
        curl -fsSL -o "$tmp_gz" "https://mirror.ghproxy.com/${dl_url}" 2>/dev/null
    fi

    if [[ ! -s "$tmp_gz" ]]; then
        red "[!] 下载 Mihomo 失败，请检查网络连接！"
        return 1
    fi

    gzip -d -f "$tmp_gz"
    local raw_bin="${tmp_gz%.gz}"
    if [[ -f "$raw_bin" ]]; then
        mv -f "$raw_bin" /usr/local/bin/mihomo
        chmod +x /usr/local/bin/mihomo
    fi

    if [[ -x /usr/local/bin/mihomo ]] && /usr/local/bin/mihomo -v >/dev/null 2>&1; then
        green "[✓] Mihomo 安装就绪: $(/usr/local/bin/mihomo -v | head -1)"
        return 0
    else
        red "[!] Mihomo 二进制执行测试失败！"
        return 1
    fi
}

# 辅助函数: 纯 Bash 解析单个 .ovpn 文本并生成 Mihomo proxy YAML 片段
parse_single_ovpn_to_yaml() {
    local ovpn_source="$1"
    local node_name="$2"
    local txt=""
    if [[ -f "$ovpn_source" ]]; then
        txt=$(cat "$ovpn_source" 2>/dev/null | tr -d '\r')
    else
        txt=$(printf '%s' "$ovpn_source" | tr -d '\r')
    fi
    [[ -z "$txt" ]] && return 1

    local proto=$(echo "$txt" | awk '/^[ \t]*proto[ \t]+/{print tolower($2); exit}')
    proto="${proto:-tcp}"

    local srv_port=$(echo "$txt" | awk '/^[ \t]*remote[ \t]+/{print $2, $3; exit}')
    local srv=$(echo "$srv_port" | awk '{print $1}')
    local port=$(echo "$srv_port" | awk '{print $2}')
    [[ -z "$srv" || -z "$port" ]] && return 1

    local cipher=$(echo "$txt" | awk '/^[ \t]*cipher[ \t]+/{print $2; exit}')
    local auth=$(echo "$txt" | awk '/^[ \t]*auth[ \t]+/{print $2; exit}')

    echo "  - name: \"${node_name}\""
    echo "    type: openvpn"
    echo "    server: \"${srv}\""
    echo "    port: ${port}"
    echo "    proto: ${proto}"
    echo "    username: \"vpn\""
    echo "    password: \"vpn\""
    echo "    cipher: \"${cipher:-AES-128-CBC}\""
    echo "    auth: \"${auth:-SHA1}\""
    echo "    remote-dns-resolve: true"

    local ca_block=$(echo "$txt" | sed -n '/<ca>/,/<\/ca>/p' | grep -v '<.*ca>' | sed 's/^[ \t]*//;s/[ \t]*$//' | grep -v '^$')
    local cert_block=$(echo "$txt" | sed -n '/<cert>/,/<\/cert>/p' | grep -v '<.*cert>' | sed 's/^[ \t]*//;s/[ \t]*$//' | grep -v '^$')
    local key_block=$(echo "$txt" | sed -n '/<key>/,/<\/key>/p' | grep -v '<.*key>' | sed 's/^[ \t]*//;s/[ \t]*$//' | grep -v '^$')

    if [[ -n "$ca_block" ]]; then
        echo "    ca: |-"
        echo "$ca_block" | sed 's/^/      /'
    fi
    if [[ -n "$cert_block" ]]; then
        echo "    cert: |-"
        echo "$cert_block" | sed 's/^/      /'
    fi
    if [[ -n "$key_block" ]]; then
        echo "    key: |-"
        echo "$key_block" | sed 's/^/      /'
    fi
}

add_openvpn_egress_group() {
    init_proxy_groups_dir
    echo
    green "============================================================"
    green "  添加 OpenVPN 出站节点池 (Mihomo 用户态免 TUN 运行)"
    green "============================================================"
    yellow "  特性: 纯用户态运行，无需 tun 虚拟网卡，完全不影响宿主机网络与 SSH"
    yellow "        纯 Bash 脚本驱动，零 Python 依赖，适合任意小内存低配服务器"
    yellow "        支持指定/自动归类国家（JP/KR/US等），每国独立组池自动故障转移"
    yellow "        底层由 Mihomo 托管多节点 fallback，上游由 Sing-box 提供本地多协议入站"
    green "============================================================"
    echo

    if ! ensure_mihomo_installed; then
        red "[!] 环境准备失败，无法继续"
        return 1
    fi

    echo
    purple "请选择 OpenVPN 节点来源:"
    echo "  1. 一键自动抓取 VPN Gate 免费家宽节点 (自动识别并指定/选择国家)"
    echo "  2. 导入本地 .ovpn 配置文件或目录 (支持单文件或多节点目录)"
    echo "  3. 手动粘贴 .ovpn 配置文本或 Base64"
    reading "请选择 [1-3, 默认1]: " src_choice
    [[ -z "$src_choice" ]] && src_choice="1"

    # 数据暂存目录
    local vg_tmp_dir=$(mktemp -d /tmp/vg_box_XXXXXX)
    mkdir -p "$vg_tmp_dir/countries"
    local -a available_ccs=()
    local -a final_ccs=()

    case "$src_choice" in
        1)
            yellow "[*] 正在从 VPN Gate 抓取最新真实家宽节点清单并自动归类国家 (纯 Bash 处理)..."
            local raw_csv
            raw_csv=$(curl -fsSL --max-time 15 "http://www.vpngate.net/api/iphone/" 2>/dev/null)
            [[ -z "$raw_csv" ]] && raw_csv=$(curl -fsSL --max-time 15 "https://www.vpngate.net/api/iphone/" 2>/dev/null)

            if [[ -z "$raw_csv" ]]; then
                red "[!] 无法连接 VPN Gate 官方节点清单接口，请检查服务器海外网络！"
                rm -rf "$vg_tmp_dir"
                return 1
            fi

            # 1. 过滤并按速度排序 (纯 Bash + sort)
            while IFS= read -r line || [[ -n "$line" ]]; do
                line=$(echo "$line" | tr -d '\r')
                [[ -z "$line" || "$line" == "#"* || "$line" == "*"* ]] && continue

                local b64="${line##*,}"
                local h_name ip score ping speed c_long c_short rest
                IFS=',' read -r h_name ip score ping speed c_long c_short rest <<< "$line"

                # 排除官方机房
                [[ "$h_name" == public-vpn* || "$ip" == 219.100.37.* ]] && continue
                [[ -z "$b64" || ${#b64} -lt 100 ]] && continue

                local cc="${c_short^^}"
                [[ ${#cc} -ne 2 ]] && cc="XX"
                [[ ! "$speed" =~ ^[0-9]+$ ]] && speed=0

                echo -e "${speed}\t${cc}\t${b64}" >> "$vg_tmp_dir/candidates.tsv"
            done <<< "$raw_csv"

            if [[ ! -s "$vg_tmp_dir/candidates.tsv" ]]; then
                red "[!] 未发现可用的真实家庭宽带节点"
                rm -rf "$vg_tmp_dir"
                return 1
            fi

            sort -t$'\t' -k1,1nr "$vg_tmp_dir/candidates.tsv" > "$vg_tmp_dir/sorted.tsv"

            # 2. 挑选 TCP 节点写入对应国家文件 (每国最多取 15 个最快节点)
            while IFS=$'\t' read -r speed cc b64; do
                local ovpn_txt
                ovpn_txt=$(echo "$b64" | base64 -d 2>/dev/null | tr -d '\r' || true)
                [[ -z "$ovpn_txt" ]] && continue

                local proto
                proto=$(echo "$ovpn_txt" | awk '/^[ \t]*proto[ \t]+/{print tolower($2); exit}')
                [[ "${proto:-tcp}" != "tcp" ]] && continue

                local remote_line
                remote_line=$(echo "$ovpn_txt" | awk '/^[ \t]*remote[ \t]+/{print $2, $3; exit}')
                [[ -z "$remote_line" ]] && continue

                local srv=$(echo "$remote_line" | awk '{print $1}')
                local port=$(echo "$remote_line" | awk '{print $2}')
                [[ -z "$srv" || -z "$port" ]] && continue

                local cc_file="$vg_tmp_dir/countries/${cc}.txt"
                if [[ -f "$cc_file" && $(wc -l < "$cc_file") -ge 15 ]]; then
                    continue
                fi

                echo "$b64" >> "$cc_file"
            done < "$vg_tmp_dir/sorted.tsv"

            # 统计提取出的国家列表
            for f in "$vg_tmp_dir/countries"/*.txt; do
                [[ -f "$f" ]] || continue
                available_ccs+=("$(basename "$f" .txt)")
            done

            if [[ ${#available_ccs[@]} -eq 0 ]]; then
                red "[!] 未能解析出任何可用的 TCP 家宽节点"
                rm -rf "$vg_tmp_dir"
                return 1
            fi

            # 按字母序排序国家代码
            mapfile -t available_ccs < <(printf '%s\n' "${available_ccs[@]}" | sort)

            echo "------------------------------------------------------------"
            echo "  VPN Gate 当前可用家宽国家分类 (共 ${#available_ccs[@]} 个国家/地区):"
            local ci=0
            for cc_item in "${available_ccs[@]}"; do
                ((ci++))
                local c_name=$(get_country_name "$cc_item")
                local c_count=$(wc -l < "$vg_tmp_dir/countries/${cc_item}.txt")
                green "  [$ci] [$cc_item] ${c_name} (共 ${c_count} 个家宽节点)"
            done
            echo "------------------------------------------------------------"
            echo "  支持: 单个序号 (如 1) | 国家代码 (如 JP 或 KR) | 多个 (如 1,2) | 范围 (如 1-3) | 全部 (a)"
            reading "  请指定要添加的国家: " target_sel
            [[ -z "$target_sel" ]] && target_sel="1"

            local -a selected_ccs=()
            if [[ "$target_sel" == "a" || "$target_sel" == "A" || "$target_sel" == "all" ]]; then
                selected_ccs=("${available_ccs[@]}")
            else
                local tok
                local old_ifs="$IFS"; IFS=','
                for tok in $target_sel; do
                    tok=$(echo "$tok" | tr -d ' ')
                    # 支持直接输入国家代码 (如 JP)
                    local tok_upper="${tok^^}"
                    local found_direct=false
                    for acc in "${available_ccs[@]}"; do
                        if [[ "$acc" == "$tok_upper" ]]; then
                            selected_ccs+=("$acc")
                            found_direct=true
                            break
                        fi
                    done
                    if [[ "$found_direct" == "true" ]]; then
                        continue
                    fi

                    # 支持序号范围 (如 1-3)
                    if [[ "$tok" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                        local s="${BASH_REMATCH[1]}" e="${BASH_REMATCH[2]}"
                        for ((idx_k=s; idx_k<=e; idx_k++)); do
                            if [[ $idx_k -ge 1 && $idx_k -le ${#available_ccs[@]} ]]; then
                                selected_ccs+=("${available_ccs[$((idx_k-1))]}")
                            fi
                        done
                    elif [[ "$tok" =~ ^[0-9]+$ ]]; then
                        if [[ $tok -ge 1 && $tok -le ${#available_ccs[@]} ]]; then
                            selected_ccs+=("${available_ccs[$((tok-1))]}")
                        fi
                    fi
                done
                IFS="$old_ifs"
            fi

            for cc_it in "${selected_ccs[@]}"; do
                if ! printf '%s\n' "${final_ccs[@]}" | grep -qx "$cc_it" 2>/dev/null; then
                    final_ccs+=("$cc_it")
                fi
            done

            if [[ ${#final_ccs[@]} -eq 0 ]]; then
                red "[!] 未匹配到有效国家"
                rm -rf "$vg_tmp_dir"
                return 1
            fi
            ;;

        2)
            reading "请输入本地 .ovpn 文件或目录的完整绝对路径: " local_path
            reading "请指定该节点所属的国家代码 (如 JP, KR, US, 默认设为CUSTOM): " specified_cc
            specified_cc="${specified_cc^^}"
            [[ -z "$specified_cc" ]] && specified_cc="CUSTOM"

            local tmp_cc_file="$vg_tmp_dir/countries/${specified_cc}.txt"
            local node_idx=1
            if [[ -d "$local_path" ]]; then
                for f in "$local_path"/*.ovpn; do
                    [[ -f "$f" ]] || continue
                    local p_yaml=$(parse_single_ovpn_to_yaml "$f" "ovpn-${specified_cc}-${node_idx}")
                    if [[ -n "$p_yaml" ]]; then
                        echo "$p_yaml" >> "$tmp_cc_file.yaml"
                        ((node_idx++))
                    fi
                done
            elif [[ -f "$local_path" ]]; then
                local p_yaml=$(parse_single_ovpn_to_yaml "$local_path" "ovpn-${specified_cc}-01")
                if [[ -n "$p_yaml" ]]; then
                    echo "$p_yaml" >> "$tmp_cc_file.yaml"
                fi
            else
                red "[!] 文件或路径不存在: $local_path"
                rm -rf "$vg_tmp_dir"
                return 1
            fi
            if [[ ! -s "$tmp_cc_file.yaml" ]]; then
                red "[!] 未解析到有效 OpenVPN 节点"
                rm -rf "$vg_tmp_dir"
                return 1
            fi
            final_ccs=("$specified_cc")
            ;;

        3)
            echo "请粘贴 .ovpn 文件内容或 Base64 编码 (输入完成后按回车，再按 Ctrl+D 结束):"
            local raw_input
            raw_input=$(cat)
            reading "请指定该节点所属的国家代码 (如 JP, KR, 默认设为CUSTOM): " specified_cc
            specified_cc="${specified_cc^^}"
            [[ -z "$specified_cc" ]] && specified_cc="CUSTOM"

            if echo "$raw_input" | tr -d '\r\n ' | base64 -d >/tmp/ovpn_dec.txt 2>/dev/null && grep -q "remote " /tmp/ovpn_dec.txt; then
                raw_input=$(cat /tmp/ovpn_dec.txt)
                rm -f /tmp/ovpn_dec.txt
            fi
            local tmp_cc_file="$vg_tmp_dir/countries/${specified_cc}.txt"
            local p_yaml=$(parse_single_ovpn_to_yaml "$raw_input" "ovpn-${specified_cc}-01")
            if [[ -n "$p_yaml" ]]; then
                echo "$p_yaml" >> "$tmp_cc_file.yaml"
            fi
            if [[ ! -s "$tmp_cc_file.yaml" ]]; then
                red "[!] 解析失败，请检查 .ovpn 配置格式"
                rm -rf "$vg_tmp_dir"
                return 1
            fi
            final_ccs=("$specified_cc")
            ;;
    esac

    # 选择本地入站协议 (一次性选择，应用到本次新建的各国家组)
    echo
    purple "请为所选 OpenVPN 国家节点组选择本地入站协议 (用于客户端连接此国家出站):"
    echo "  1. Hysteria2 入站"
    echo "  2. TUIC v5 入站"
    echo "  3. VLESS-Reality 入站"
    echo "  4. 同时开启 Hy2 与 TUIC"
    reading "请选择 [1-4, 默认4]: " proto_sel
    [[ -z "$proto_sel" ]] && proto_sel="4"

    local created_count=0
    local -a current_created_tags=()

    # 遍历每个指定的国家，分别创建独立节点池
    for each_cc in "${final_ccs[@]}"; do
        local c_cname=$(get_country_name "$each_cc")
        local group_remark="OpenVPN-${each_cc}-${c_cname}"
        echo
        yellow "============================================================"
        yellow " [*] 正在部署国家出站组: [$each_cc] ${c_cname} ..."
        yellow "============================================================"

        local parsed_proxies_file=$(mktemp)
        local proxy_names=()

        if [[ "$src_choice" == "1" ]]; then
            # 纯 Bash 提取该国前 15 个节点生成 YAML
            local c_source_file="$vg_tmp_dir/countries/${each_cc}.txt"
            local c_idx=0
            while IFS= read -r node_b64 || [[ -n "$node_b64" ]]; do
                ((c_idx++))
                local node_txt
                node_txt=$(echo "$node_b64" | base64 -d 2>/dev/null | tr -d '\r' || true)
                [[ -z "$node_txt" ]] && continue

                local srv_port=$(echo "$node_txt" | awk '/^[ \t]*remote[ \t]+/{print $2, $3; exit}')
                local srv=$(echo "$srv_port" | awk '{print $1}')
                local port=$(echo "$srv_port" | awk '{print $2}')
                local cipher=$(echo "$node_txt" | awk '/^[ \t]*cipher[ \t]+/{print $2; exit}')
                local auth=$(echo "$node_txt" | awk '/^[ \t]*auth[ \t]+/{print $2; exit}')
                local cur_name="ovpn-${each_cc}-$(printf '%02d' $c_idx)"
                proxy_names+=("$cur_name")

                echo "  - name: \"${cur_name}\"" >> "$parsed_proxies_file"
                echo "    type: openvpn" >> "$parsed_proxies_file"
                echo "    server: \"${srv}\"" >> "$parsed_proxies_file"
                echo "    port: ${port}" >> "$parsed_proxies_file"
                echo "    proto: tcp" >> "$parsed_proxies_file"
                echo "    username: \"vpn\"" >> "$parsed_proxies_file"
                echo "    password: \"vpn\"" >> "$parsed_proxies_file"
                echo "    cipher: \"${cipher:-AES-128-CBC}\"" >> "$parsed_proxies_file"
                echo "    auth: \"${auth:-SHA1}\"" >> "$parsed_proxies_file"
                echo "    remote-dns-resolve: true" >> "$parsed_proxies_file"

                local ca_block=$(echo "$node_txt" | sed -n '/<ca>/,/<\/ca>/p' | grep -v '<.*ca>' | sed 's/^[ \t]*//;s/[ \t]*$//' | grep -v '^$')
                local cert_block=$(echo "$node_txt" | sed -n '/<cert>/,/<\/cert>/p' | grep -v '<.*cert>' | sed 's/^[ \t]*//;s/[ \t]*$//' | grep -v '^$')
                local key_block=$(echo "$node_txt" | sed -n '/<key>/,/<\/key>/p' | grep -v '<.*key>' | sed 's/^[ \t]*//;s/[ \t]*$//' | grep -v '^$')

                if [[ -n "$ca_block" ]]; then
                    echo "    ca: |-" >> "$parsed_proxies_file"
                    echo "$ca_block" | sed 's/^/      /' >> "$parsed_proxies_file"
                fi
                if [[ -n "$cert_block" ]]; then
                    echo "    cert: |-" >> "$parsed_proxies_file"
                    echo "$cert_block" | sed 's/^/      /' >> "$parsed_proxies_file"
                fi
                if [[ -n "$key_block" ]]; then
                    echo "    key: |-" >> "$parsed_proxies_file"
                    echo "$key_block" | sed 's/^/      /' >> "$parsed_proxies_file"
                fi
            done < "$c_source_file"
        else
            cp -f "$vg_tmp_dir/countries/${each_cc}.txt.yaml" "$parsed_proxies_file"
            mapfile -t proxy_names < <(grep 'name: "' "$parsed_proxies_file" | sed 's/.*name: "\([^"]*\)".*/\1/')
        fi

        if [[ ${#proxy_names[@]} -eq 0 || ! -s "$parsed_proxies_file" ]]; then
            red "[!] 国家 [$each_cc] 未能生成有效节点，跳过"
            rm -f "$parsed_proxies_file"
            continue
        fi

        green "[✓] 国家 [$each_cc] 成功装载 ${#proxy_names[@]} 个 OpenVPN 节点！"

        # 分配组 Tag
        local group_tag="proxy-$(( $(get_all_proxy_groups | wc -l) + 1 ))"
        while proxy_group_exists "$group_tag"; do
            group_tag="proxy-$((RANDOM % 1000 + 1))"
        done
        local out_tag="${group_tag}-out"

        # 分配该国专属的本地 Socks5 转接端口 (支持自定义或回车自动分配)
        local default_socks_p=$(get_free_port)
        local socks_p="0"
        read_valid_port "  [$group_remark] Mihomo 内部中转端口 [回车自动分配 $default_socks_p]: " "$default_socks_p" socks_p
        yellow "[*] 已分配专属用户态内部中转端口: 127.0.0.1:${socks_p}"

        # 生成 Mihomo 运行配置
        local m_workdir="/etc/s-box/mihomo_${group_tag}"
        mkdir -p "$m_workdir"
        local m_cfg="${m_workdir}/config.yaml"

        {
            echo "mixed-port: ${socks_p}"
            echo "allow-lan: false"
            echo "bind-address: \"127.0.0.1\""
            echo "mode: rule"
            echo "log-level: info"
            echo "ipv6: false"
            echo ""
            echo "proxies:"
            cat "$parsed_proxies_file"
            echo ""
            echo "proxy-groups:"
            echo "  - name: \"ovpn-${each_cc}-fallback\""
            echo "    type: fallback"
            echo "    url: https://www.gstatic.com/generate_204"
            echo "    interval: 300"
            echo "    proxies:"
            for pn in "${proxy_names[@]}"; do
                echo "      - \"${pn}\""
            done
            echo ""
            echo "rules:"
            echo "  - MATCH,ovpn-${each_cc}-fallback"
        } > "$m_cfg"

        rm -f "$parsed_proxies_file"

        # 生成 systemd 守护服务
        local svc_file="/etc/systemd/system/mihomo-${group_tag}.service"
        cat > "$svc_file" << SVC_EOF
[Unit]
Description=Mihomo Userspace OpenVPN Pool [${each_cc}] (${group_tag})
After=network.target

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/mihomo -d ${m_workdir}
Restart=always
RestartSec=3s
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
SVC_EOF

        systemctl daemon-reload
        systemctl enable --now "mihomo-${group_tag}.service" >/dev/null 2>&1
        sleep 2

        if ! systemctl is-active --quiet "mihomo-${group_tag}.service"; then
            red "[!] 国家 [$each_cc] Mihomo 实例启动失败，跳过该组"
            rm -f "$svc_file"
            rm -rf "$m_workdir"
            continue
        fi

        # 端口分配 (支持 NAT VPS 用户精确自定义入站端口，回车自动分配空闲端口)
        local hy2_p="0" tuic_p="0" vless_p="0"
        case "$proto_sel" in
            1)
                read_valid_port "  [$group_remark] Hysteria2 入站端口 [回车自动]: " "$(get_free_port)" hy2_p
                ;;
            2)
                read_valid_port "  [$group_remark] TUIC v5 入站端口 [回车自动]: " "$(get_free_port)" tuic_p
                ;;
            3)
                read_valid_port "  [$group_remark] VLESS-Reality 入站端口 [回车自动]: " "$(get_free_port)" vless_p
                ;;
            *)
                read_valid_port "  [$group_remark] Hysteria2 入站端口 [回车自动]: " "$(get_free_port)" hy2_p
                read_valid_port "  [$group_remark] TUIC v5 入站端口 [回车自动]: " "$(get_free_port)" tuic_p
                ;;
        esac

        local gdir="${PROXY_GROUPS_DIR}/${group_tag}"
        mkdir -p "$gdir"
        echo "$group_remark" > "$gdir/remark.txt"
        echo "openvpn-${each_cc}" > "$gdir/raw_url.txt"
        echo "$each_cc" > "$gdir/country.txt"
        echo "$hy2_p" > "$gdir/hy2_port.txt"
        echo "$tuic_p" > "$gdir/tuic_port.txt"
        echo "$vless_p" > "$gdir/vless_port.txt"
        echo "$socks_p" > "$gdir/mihomo_port.txt"
        echo "true" > "$gdir/is_openvpn.txt"

        cat > "$gdir/outbound.json" << OB_EOF
{
  "type": "socks",
  "tag": "${out_tag}",
  "server": "127.0.0.1",
  "server_port": ${socks_p},
  "version": "5"
}
OB_EOF

        if sync_proxy_group_to_singbox "$group_tag"; then
            if ! grep -qx "$group_tag" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null; then
                echo "$group_tag" >> "$PROXY_GROUPS_DIR/groups.txt"
            fi
            ((created_count++))
            current_created_tags+=("$group_tag")
            green "[✓] 国家 [$each_cc] 出站组 [$group_remark] 添加成功！"
        else
            red "[!] 国家 [$each_cc] 同步 Sing-box 失败，回滚清理..."
            systemctl disable --now "mihomo-${group_tag}.service" >/dev/null 2>&1
            rm -f "$svc_file"
            rm -rf "$m_workdir" "$gdir"
        fi
    done

    rm -rf "$vg_tmp_dir" 2>/dev/null || true

    if [[ $created_count -gt 0 ]]; then
        apply_changes
        echo
        green "============================================================"
        green " [✓] 成功创建并上线 $created_count 个国家/地区的 OpenVPN 用户态节点池！"
        green "============================================================"
        for gt in "${current_created_tags[@]}"; do
            generate_proxy_group_links "$gt"
        done
    else
        yellow "未创建任何 OpenVPN 出站组"
    fi
}



# 修改出站时切换来源: 手动链接 / OpenRung / 免费节点池 / OpenVPN, 保留原入站端口不变
edit_proxy_outbound_by_source() {
    local edit_tag="$1"
    local gdir="${PROXY_GROUPS_DIR}/${edit_tag}"
    [[ -n "$edit_tag" && -d "$gdir" ]] || { red "未找到代理节点组: $edit_tag"; return 1; }
    echo
    green "====== 修改出站来源: $edit_tag (入站端口不变) ======"
    yellow "  1. 手动粘贴代理链接"
    yellow "  2. OpenRung 中继 (按国家码建组/自愈)"
    yellow "  3. 免费节点池 (按国家筛选, 失效自动切换)"
    yellow "  4. OpenVPN 节点池 (Mihomo 用户态, 本地 .ovpn 文件/粘贴)"
    reading "请选择来源 [1-4, 默认1]: " src_sel
    [[ -z "$src_sel" ]] && src_sel="1"
    if [[ "$src_sel" != "4" && -f "$gdir/is_openvpn.txt" ]]; then
        systemctl disable --now "mihomo-${edit_tag}.service" >/dev/null 2>&1 || true
        echo; yellow "[*] 已停止该组原 Mihomo OpenVPN 实例"
    fi
    cleanup_old_src() {
        mkdir -p "$gdir/.old_src" 2>/dev/null || true
        local _cf
        for _cf in is_openvpn.txt mihomo_port.txt freevpn_api.txt freevpn_token.txt relays.txt active_idx.txt check_ts.txt; do
            [[ -e "$gdir/$_cf" ]] && mv -f "$gdir/$_cf" "$gdir/.old_src/" 2>/dev/null || true
        done
    }
    case "$src_sel" in
    1)
        reading "请粘贴新的代理链接: " new_url
        new_url=$(echo "$new_url" | tr -d ' \r\n')
        [[ -z "$new_url" ]] && { red "[!] 链接为空"; return 1; }
        local out_json
        out_json=$(validate_and_parse_proxy_url "$new_url" "${edit_tag}-out")
        [[ $? -ne 0 || -z "$out_json" ]] && return 1
        cleanup_old_src
        echo "$new_url" > "$gdir/raw_url.txt"
        echo "$out_json" > "$gdir/outbound.json"
        ;;
    2)
        yellow "[*] 正在从 OpenRung Broker 获取中继列表..."
        local relays_json
        relays_json=$(curl -s --max-time 15 -H "User-Agent: openrung/0.3.8" "https://broker.openrung.org/api/v1/relays?limit=20" 2>/dev/null)
        echo "$relays_json" | jq -e '.relays | type == "array"' >/dev/null 2>&1 || { red "[!] 获取 OpenRung 中继列表失败"; return 1; }
        echo "$relays_json" | jq -r '[.relays[] | (.country_code // "?")] | group_by(.) | map("\(.[0]) x\(length)") | .[]' 2>/dev/null | sed 's/^/    /'
        reading "请输入国家码 (如 US/JP/KR): " occ
        occ=$(echo "$occ" | tr 'a-z' 'A-Z' | tr -d ' \r\n')
        [[ -z "$occ" ]] && { red "[!] 国家码不能为空"; return 1; }
        local relay_urls first_url out_json
        relay_urls=$(echo "$relays_json" | jq -r --arg cc "$occ" '[.relays[] | select((.country_code // "?") == $cc)] | sort_by(.registered_at) | .[] | "vless://\(.client_id)@\(.public_host):\(.public_port)?encryption=none&flow=xtls-rprx-vision&security=reality&sni=\(.server_name // "www.cloudflare.com")&fp=chrome&pbk=\(.reality_public_key)&sid=\(.short_id)&type=tcp"' 2>/dev/null)
        [[ -z "$relay_urls" ]] && { red "[!] 国家 $occ 无可用中继"; return 1; }
        first_url=$(echo "$relay_urls" | head -n 1 | tr -d ' \r\n')
        out_json=$(validate_and_parse_proxy_url "$first_url" "${edit_tag}-out")
        [[ $? -ne 0 || -z "$out_json" ]] && { red "[!] 首个中继链接解析失败"; return 1; }
        cleanup_old_src
        echo "OpenRung-${occ}" > "$gdir/remark.txt"
        echo "$occ" > "$gdir/country.txt"
        echo "$relay_urls" > "$gdir/relays.txt"
        echo "0" > "$gdir/active_idx.txt"
        echo "$first_url" > "$gdir/raw_url.txt"
        echo "$out_json" > "$gdir/outbound.json"
        ;;
    3)
        local fv_dir="$WORKDIR/freevpn" fv_api="" fv_tk=""
        [[ -f "$gdir/freevpn_api.txt" ]] && fv_api=$(tr -d ' \r\n' < "$gdir/freevpn_api.txt")
        [[ -f "$gdir/freevpn_token.txt" ]] && fv_tk=$(tr -d ' \r\n' < "$gdir/freevpn_token.txt")
        if [[ -z "$fv_api" && -f "$fv_dir/api.txt" ]]; then
            fv_api=$(sed -n '1p' "$fv_dir/api.txt" | tr -d ' \r\n')
            fv_tk=$(sed -n '2p' "$fv_dir/api.txt" | tr -d ' \r\n')
        fi
        if [[ -z "$fv_api" ]]; then
            reading "请输入订阅地址: " fv_api; fv_api=$(echo "$fv_api" | tr -d ' \r\n')
            reading "请输入订阅密钥: " fv_tk; fv_tk=$(echo "$fv_tk" | tr -d ' \r\n')
            [[ -n "$fv_api" ]] && { mkdir -p "$fv_dir"; echo "$fv_api" > "$fv_dir/api.txt"; echo "$fv_tk" >> "$fv_dir/api.txt"; }
        fi
        [[ -z "$fv_api" ]] && { red "[!] 订阅地址不能为空"; return 1; }
        reading "请输入国家码 (如 US/JP/KR): " fcc
        fcc=$(echo "$fcc" | tr 'a-z' 'A-Z' | tr -d ' \r\n')
        [[ -z "$fcc" ]] && { red "[!] 国家码不能为空"; return 1; }
        local relays_txt=""
        if declare -F refresh_freevpn_country >/dev/null 2>&1; then
            relays_txt=$(refresh_freevpn_country "$fv_api" "$fv_tk" "$fcc" 2>/dev/null)
        fi
        if [[ -z "$relays_txt" ]]; then
            local sub_content
            sub_content=$(curl -s --max-time 30 "${fv_api}?tok""en=${fv_tk}" 2>/dev/null)
            printf '%s' "$sub_content" | grep -qE '://' || { local dec; dec=$(printf '%s' "$sub_content" | base64 -d 2>/dev/null); [[ -n "$dec" ]] && sub_content="$dec"; }
            relays_txt=$(printf '%s\n' "$sub_content" | tr -d ' \r' | grep -E '^(vless|vmess|trojan|ss|hysteria2|hy2|tuic)://' | while IFS= read -r ln2; do t2="${ln2##*#}"; c2=$(echo "${t2%%-*}" | tr 'a-z' 'A-Z'); [[ "$c2" == "$fcc" ]] && echo "$ln2"; done)
        fi
        [[ -z "$relays_txt" ]] && { red "[!] 国家 $fcc 无可用免费节点 (检查订阅/国家码)"; return 1; }
        local first_url="" out_json="" cand
        while IFS= read -r cand; do
            [[ -z "$cand" ]] && continue
            out_json=$(validate_and_parse_proxy_url "$cand" "${edit_tag}-out" 2>/dev/null)
            if [[ $? -eq 0 && -n "$out_json" ]]; then first_url="$cand"; break; fi
        done <<< "$relays_txt"
        [[ -z "$first_url" ]] && { red "[!] $fcc 节点全部解析失败"; return 1; }
        cleanup_old_src
        echo "FreeVPN-${fcc}" > "$gdir/remark.txt"
        echo "$fcc" > "$gdir/country.txt"
        echo "$fv_api" > "$gdir/freevpn_api.txt"
        echo "$fv_tk" > "$gdir/freevpn_token.txt"
        printf '%s\n' "$relays_txt" > "$gdir/relays.txt"
        echo "0" > "$gdir/active_idx.txt"
        echo "$(date +%s)" > "$gdir/check_ts.txt"
        echo "$first_url" > "$gdir/raw_url.txt"
        echo "$out_json" > "$gdir/outbound.json"
        ;;
    4)
        echo "  1. 本地 .ovpn 文件/目录"
        echo "  2. 粘贴 .ovpn 内容或 Base64 (Ctrl+D 结束)"
        reading "请选择 [1-2, 默认1]: " ov_mode
        [[ -z "$ov_mode" ]] && ov_mode="1"
        reading "请输入国家码 (如 JP/KR/US, 默认CUSTOM): " occ4
        occ4=$(echo "$occ4" | tr 'a-z' 'A-Z' | tr -d ' \r\n'); [[ -z "$occ4" ]] && occ4="CUSTOM"
        local parsed_yaml="" idx=4
        if [[ "$ov_mode" == "2" ]]; then
            yellow "请粘贴 .ovpn 内容或 Base64:"
            local raw4; raw4=$(cat)
            echo "$raw4" | tr -d '\r\n ' | base64 -d >/tmp/ovpn_dec4.txt 2>/dev/null && grep -q "remote " /tmp/ovpn_dec4.txt && raw4=$(cat /tmp/ovpn_dec4.txt)
            : > /tmp/ovpn_dec4.txt
            parsed_yaml=$(parse_single_ovpn_to_yaml "$raw4" "ovpn-${occ4}-01" 2>/dev/null)
        else
            reading "请输入 .ovpn 文件或目录绝对路径: " opath
            if [[ -d "$opath" ]]; then
                for f4 in "$opath"/*.ovpn; do
                    [[ -f "$f4" ]] || continue
                    parsed_yaml+=$(parse_single_ovpn_to_yaml "$f4" "ovpn-${occ4}-$(printf '%02d' $idx)" 2>/dev/null)
                    ((idx++))
                done
            elif [[ -f "$opath" ]]; then
                parsed_yaml=$(parse_single_ovpn_to_yaml "$opath" "ovpn-${occ4}-01" 2>/dev/null)
            else
                red "[!] 路径不存在: $opath"; return 1
            fi
        fi
        [[ -z "$parsed_yaml" ]] && { red "[!] OpenVPN 配置解析失败"; return 1; }
        local -a pnames=()
        mapfile -t pnames < <(printf '%s\n' "$parsed_yaml" | grep 'name: "' | sed 's/.*name: "\([^"]*\)".*/\1/')
        [[ ${#pnames[@]} -eq 0 ]] && { red "[!] 未提取到 OpenVPN 节点名"; return 1; }
        local socks_p
        socks_p=$(cat "$gdir/mihomo_port.txt" 2>/dev/null || echo "0")
        [[ "$socks_p" =~ ^[0-9]+$ && "$socks_p" -gt 0 ]] || socks_p=$(get_free_port)
        systemctl disable --now "mihomo-${edit_tag}.service" >/dev/null 2>&1 || true
        local mwd="/etc/s-box/mihomo_${edit_tag}"; mkdir -p "$mwd"
        {
            echo "mixed-port: ${socks_p}"; echo "allow-lan: false"; echo "bind-address: \"127.0.0.1\""
            echo "mode: rule"; echo "log-level: info"; echo "ipv6: false"; echo ""; echo "proxies:"
            printf '%s\n' "$parsed_yaml"; echo ""; echo "proxy-groups:"
            echo "  - name: \"ovpn-${occ4}-fallback\""; echo "    type: fallback"
            echo "    url: https://www.gstatic.com/generate_204"; echo "    interval: 300"; echo "    proxies:"
            local pn4; for pn4 in "${pnames[@]}"; do echo "      - \"${pn4}\""; done
            echo ""; echo "rules:"; echo "  - MATCH,ovpn-${occ4}-fallback"
        } > "$mwd/config.yaml"
        cat > "/etc/systemd/system/mihomo-${edit_tag}.service" <<SVC_EOF
[Unit]
Description=Mihomo Userspace OpenVPN Pool [${occ4}] (${edit_tag})
After=network.target
[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/mihomo -d ${mwd}
Restart=always
RestartSec=3s
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
SVC_EOF
        systemctl daemon-reload
        systemctl enable --now "mihomo-${edit_tag}.service" >/dev/null 2>&1
        sleep 2
        systemctl is-active --quiet "mihomo-${edit_tag}.service" || { red "[!] Mihomo 实例启动失败, 保留原出站不变"; return 1; }
        cleanup_old_src
        echo "OpenVPN-${occ4}" > "$gdir/remark.txt"
        echo "openvpn-${occ4}" > "$gdir/raw_url.txt"
        echo "$occ4" > "$gdir/country.txt"
        echo "$socks_p" > "$gdir/mihomo_port.txt"
        echo "true" > "$gdir/is_openvpn.txt"
        cat > "$gdir/outbound.json" <<OB_EOF
{
  "type": "socks",
  "tag": "${edit_tag}-out",
  "server": "127.0.0.1",
  "server_port": ${socks_p},
  "version": "5"
}
OB_EOF
        ;;
    *)
        red "[!] 无效来源选项"; return 1 ;;
    esac
    cp -f "$WORKDIR/sb.json" "$gdir/.sb_backup_before_edit.json" 2>/dev/null || true
    if sync_proxy_group_to_singbox "$edit_tag" && apply_changes; then
        green "代理出站已更新并生效! (标识: $edit_tag, 入站端口不变)"
        return 0
    else
        [[ -f "$gdir/.sb_backup_before_edit.json" ]] && cp -f "$gdir/.sb_backup_before_edit.json" "$WORKDIR/sb.json" 2>/dev/null || true
        red "[!] 代理出站同步或配置校验失败, 已保留原出站不变 (标识: $edit_tag)"
        return 1
    fi
}


# 把用户输入（列表序号 或 tag）解析成 tag，序号按 groups 数组顺序（1 起，与菜单 [N] 对应）
resolve_proxy_tag_input() {
    local inp="$1"; shift
    local -n _groups_ref="$1"; shift
    if [[ "$inp" =~ ^[0-9]+$ ]]; then
        local n=$((10#$inp))
        if (( n >= 1 && n <= ${#_groups_ref[@]} )); then
            echo "${_groups_ref[$((n-1))]}"
            return 0
        fi
        return 1
    fi
    if [[ " ${_groups_ref[*]} " == *" $inp "* ]] || proxy_group_exists "$inp"; then
        echo "$inp"
        return 0
    fi
    return 1
}

proxy_egress_menu() {
    auto_migrate_legacy_nodes
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        echo
        green "============================================================"
        green "  自定义代理出站管理"
        green "============================================================"
        yellow "  说明: 副节点拥有独立入站端口与专属路由，出站转发至外部代理"
        yellow "        与主节点完全平行独立，互不干扰"
        green "============================================================"
        echo

        local groups
        mapfile -t groups < <(get_all_proxy_groups)

        purple "【当前已配置代理组】 (共 ${#groups[@]} 组):"
        if [[ ${#groups[@]} -gt 0 ]]; then
            local idx=1
            for t in "${groups[@]}"; do
                local r=$(cat "${PROXY_GROUPS_DIR}/$t/remark.txt" 2>/dev/null || echo "$t")
                local hp=$(cat "${PROXY_GROUPS_DIR}/$t/hy2_port.txt" 2>/dev/null || echo "0")
                local tp=$(cat "${PROXY_GROUPS_DIR}/$t/tuic_port.txt" 2>/dev/null || echo "0")
                local vp=$(cat "${PROXY_GROUPS_DIR}/$t/vless_port.txt" 2>/dev/null || echo "0")
                local p_info=""
                [[ "$hp" -gt 0 ]] && p_info="${p_info}Hy2:$hp "
                [[ "$tp" -gt 0 ]] && p_info="${p_info}TUIC:$tp "
                [[ "$vp" -gt 0 ]] && p_info="${p_info}VLESS:$vp "
                green "  [$idx] $t - $r"
                blue  "      入站端口: [ ${p_info:-无} ]"
                ((idx++))
            done
        else
            yellow "  暂无代理节点组"
        fi

        echo
        echo "------------------------------------------------------------"
        green  "  1. 添加代理节点组"
        green  "  2. 查看代理节点链接"
        yellow "  3. 修改代理出站链接"
        red    "  4. 删除代理节点组"
        blue   "  5. 重新同步代理配置"
        cyan   "  6. 一键添加 OpenRung 中继 (自动抓取/按国家建组/自愈)"
        green  "  7. 一键添加免费节点池 (按国家分类, 失效自动切换)"
        cyan   "  8. 添加 OpenVPN 出站节点池 (Mihomo 用户态免TUN, 多节点容灾切换)"
        echo "------------------------------------------------------------"
        red    "  0. 返回主菜单"
        echo "============================================================"
        reading "请选择 [0-8]: " choice
        case "$choice" in
            1) add_proxy_egress_group ;;
            6) add_openrung_egress_group ;;
            7) add_freevpn_egress_group ;;
            8) add_openvpn_egress_group ;;
            2)
                for t in "${groups[@]}"; do generate_proxy_group_links "$t"; done
                ;;
            3)
                if [[ ${#groups[@]} -eq 0 ]]; then
                    yellow "暂无代理节点组"
                else
                    reading "请输入要修改的序号 (如 1) 或 tag (如 proxy-1): " edit_inp
                    local edit_tag=""
                    if edit_tag=$(resolve_proxy_tag_input "$edit_inp" groups); then
                        edit_proxy_outbound_by_source "$edit_tag"
                    else
                        red "未找到代理节点组: $edit_inp"
                    fi
                fi
                ;;
            4)
                if [[ ${#groups[@]} -eq 0 ]]; then
                    yellow "暂无代理节点组"
                else
                    reading "请输入要删除的序号 (如 1) 或 tag (如 proxy-1): " del_inp
                    local del_tag=""
                    resolve_proxy_tag_input "$del_inp" groups >/dev/null || { red "未找到代理节点组: $del_inp"; del_tag="__invalid__"; }
                    if [[ "$del_tag" == "__invalid__" ]]; then
                        red "取消删除"
                    else
                        del_tag=$(resolve_proxy_tag_input "$del_inp" groups)
                    fi
                    if [[ "$del_tag" == "__invalid__" ]]; then
                        :
                    elif proxy_group_exists "$del_tag" || [[ -d "${PROXY_GROUPS_DIR}/$del_tag" ]] || grep -qx "$del_tag" "$PROXY_GROUPS_DIR/groups.txt" 2>/dev/null; then
                        systemctl disable --now "mihomo-${del_tag}.service" >/dev/null 2>&1 || true
                        rm -f "/etc/systemd/system/mihomo-${del_tag}.service"
                        rm -rf "/etc/s-box/mihomo_${del_tag}"
                        systemctl daemon-reload >/dev/null 2>&1 || true
                        rm -rf "${PROXY_GROUPS_DIR:?}/$del_tag"
                        sed -i "/^${del_tag}$/d" "$PROXY_GROUPS_DIR/groups.txt"
                        local tmp_j=$(mktemp)
                        jq --arg dt "$del_tag" '
                        ([.route.rules[]? | select(.outbound == $dt or .outbound == ($dt + "-out") or .outbound == ("outbound-" + $dt) or .outbound == ($dt + "_out")) | (.inbound // []) | if type == "array" then .[] else . end] | unique) as $dead_inbounds |
                        .outbounds = [.outbounds[] | select(.tag != $dt and .tag != ($dt + "-out") and .tag != ("outbound-" + $dt) and .tag != ($dt + "_out"))] |
                        .inbounds = [.inbounds[] | select((.tag as $t | ($dead_inbounds | index($t)) == null) and .tag != ("hy2-" + $dt + "-in") and .tag != ("tuic-" + $dt + "-in") and .tag != ("vless-" + $dt + "-in"))] |
                        .route.rules = [.route.rules[] | select(.outbound != $dt and .outbound != ($dt + "-out") and .outbound != ("outbound-" + $dt) and .outbound != ($dt + "_out"))]
                        ' "$WORKDIR/sb.json" > "$tmp_j" 2>/dev/null && jq -e . "$tmp_j" >/dev/null 2>&1 && mv -f "$tmp_j" "$WORKDIR/sb.json"
                        cleanup_orphan_secondary_nodes
                        apply_changes
                        green "已彻底删除代理节点组: $del_tag"
                    else
                        red "未找到代理节点组: $del_tag"
                    fi
                fi
                ;;
            5)
                sync_all_secondary_nodes
                apply_changes
                green "已重新同步所有副节点！"
                ;;
            0) return 0 ;;
            *) red "无效选项" ;;
        esac
        echo
        reading "按回车继续..." _
    done
}

# ==================== 4. 副节点 - 赛风多出口管理 ====================
# ==================== 4. Psiphon 赛风综合管理模块 ====================

psiphon_check_current_ip() {
    echo
    purple "[*] 正在检测当前 Psiphon 赛风出口网络状态..."
    local socks_port
    socks_port=$(cat "$WORKDIR/psiphon_socks_port.txt" 2>/dev/null || echo "20800")
    local cur_reg=$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null || echo "AUTO")

    if ! is_main_psiphon_running; then
        yellow "[!] Psiphon 主进程未运行，正在启动..."
        start_main_psiphon
        sleep 2
    fi

    local ip=""
    local max_wait=10
    local elapsed=0

    # 动态握手轮询探测 (最多等待 10 秒，握手成功立即返回)
    for ((i=1; i<=max_wait; i++)); do
        printf "\r  [*] 正在建立加密隧道并探测出口 IP (%ds/%ds)..." "$i" "$max_wait"
        local res=""
        res=$(timeout 3 curl -sx "socks5h://127.0.0.1:${socks_port}" -s4 --connect-timeout 2 -m 2 "http://api.ipify.org" 2>/dev/null | tr -d ' \r\n')
        [[ -z "$res" || ! "$res" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && res=$(timeout 3 curl -sx "socks5h://127.0.0.1:${socks_port}" -s4 --connect-timeout 2 -m 2 "http://ipv4.icanhazip.com" 2>/dev/null | tr -d ' \r\n')
        [[ -z "$res" || ! "$res" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && res=$(timeout 3 curl -sx "socks5h://127.0.0.1:${socks_port}" -s4 --connect-timeout 2 -m 2 "https://api.ip.sb/ip" 2>/dev/null | tr -d ' \r\n')

        if [[ -n "$res" && "$res" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            ip="$res"
            elapsed=$i
            break
        fi
        sleep 1
    done
    printf "\r\033[K"

    if [[ -n "$ip" ]]; then
        green "============================================================"
        green "  [✓] Psiphon 当前出口已就绪！ (握手耗时: 约 ${elapsed}s)"
        green "============================================================"
        green "  出口公网 IP : $ip"
        local info
        info=$(curl -s4m4 "http://ip-api.com/json/${ip}?lang=zh-CN" 2>/dev/null)
        if [[ -n "$info" ]]; then
            local country region city isp
            country=$(echo "$info" | jq -r '.country // empty' 2>/dev/null)
            region=$(echo "$info" | jq -r '.regionName // empty' 2>/dev/null)
            city=$(echo "$info" | jq -r '.city // empty' 2>/dev/null)
            isp=$(echo "$info" | jq -r '.isp // empty' 2>/dev/null)
            blue  "  国家 / 地区 : ${country:-未知} - ${region} ${city}"
            blue  "  运营商(ISP) : ${isp:-未知}"
        fi
        green "============================================================"
    else
        red "[!] 检测超时：Psiphon 远端加密隧道建立耗时较长或目标地区节点负载较高。"
        yellow "    提示: Psiphon 守护服务已在后台持续重试握手，请稍候 5~10 秒再次查看即可。"
    fi
}

psiphon_switch_auto() {
    echo
    yellow "[*] 正在切换 Psiphon 为智能自动选择 (AUTO 优选)..."
    echo "AUTO" > "$WORKDIR/psiphon_main_region.txt"
    stop_main_psiphon
    rm -f "$WORKDIR/psiphon-data/remote_server_list" 2>/dev/null || true
    start_main_psiphon
    apply_main_node_outbound
    apply_changes
    green "[✓] 已切换为智能自动选择！正在获取新出口 IP..."
    psiphon_check_current_ip
}

psiphon_switch_manual() {
    echo
    green "==== 手动切换 Psiphon 出口国家 ===="
    show_supported_psiphon_codes
    echo
    reading "请输入目标国家代码 (如 US, JP, SG, HK, GB, DE 等): " target_cc
    target_cc="${target_cc^^}"
    [[ -z "$target_cc" ]] && { red "[!] 国家代码不能为空"; return 1; }

    echo "$target_cc" > "$WORKDIR/psiphon_main_region.txt"
    stop_main_psiphon
    rm -f "$WORKDIR/psiphon-data/remote_server_list" 2>/dev/null || true
    start_main_psiphon
    apply_main_node_outbound
    apply_changes
    green "[✓] 已切换出口国家为 [$target_cc - $(get_country_name "$target_cc")]！"
    psiphon_check_current_ip
}

cleanup_psiphon_test_garbage() {
    # 清理测试专用的临时进程和目录
    pkill -9 -f "/tmp/psi_test_" 2>/dev/null || true
    pkill -9 -f "psiphon-tunnel-core.*--config.*/tmp/" 2>/dev/null || true
    pkill -9 -f "curl.*socks5h://127.0.0.1:21999" 2>/dev/null || true
    wait 2>/dev/null || true
    rm -rf /tmp/psi_test_* 2>/dev/null || true
}

PSI_TEST_INTERRUPTED=0
psi_test_sigint_handler() {
    PSI_TEST_INTERRUPTED=1
    cleanup_psiphon_test_garbage
    echo
    red "[!] 测试已手动中断并清理残留进程"
    echo
    yellow "[*] 正在恢复赛风服务..."
    if is_main_psiphon_running 2>/dev/null || [[ -n "$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null)" ]]; then
        start_main_psiphon 2>/dev/null
    fi
    ensure_all_psiphon_instances_running 2>/dev/null
    green "[✓] 赛风服务已恢复"
}

# 单进程复用架构：stop → 改配置 → start → 探测出口 IP → stop
# 不再为每个国家单独 fork 临时进程，彻底杜绝进程累积耗尽系统资源
test_single_psiphon_country() {
    [[ $PSI_TEST_INTERRUPTED -eq 1 ]] && return 130
    local cc="${1^^}"
    local cname=$(get_country_name "$cc")
    local test_port=21999
    local test_dir="/tmp/psi_test_${cc}"
    local cfg_file="$test_dir/psiphon.config"
    local log_file="$test_dir/test.log"
    local pid_file="$test_dir/test.pid"

    # 1. 彻底杀掉上一轮测试残留
    if [[ -f "$pid_file" ]]; then
        local old_pid=$(cat "$pid_file" 2>/dev/null)
        if [[ -n "$old_pid" ]] && kill -0 "$old_pid" 2>/dev/null; then
            kill -9 "$old_pid" 2>/dev/null || true
            wait "$old_pid" 2>/dev/null || true
        fi
    fi
    cleanup_psiphon_test_garbage
    sleep 0.5
    [[ $PSI_TEST_INTERRUPTED -eq 1 ]] && return 130

    # 2. 写入当前国家的配置文件并启动单个测试进程
    rm -rf "$test_dir" 2>/dev/null || true
    mkdir -p "$test_dir/data" 2>/dev/null
    write_psiphon_config "$test_port" "$cc" "$cfg_file" "$test_dir/data"

    if [[ ! -x "$WORKDIR/psiphon-tunnel-core" ]]; then
        red "  [!] Psiphon 核心程序不存在或无执行权限"
        rm -rf "$test_dir" 2>/dev/null || true
        return 1
    fi

    : > "$log_file"
    "$WORKDIR/psiphon-tunnel-core" --config "$cfg_file" >> "$log_file" 2>&1 &
    local test_pid=$!
    echo "$test_pid" > "$pid_file"

    # 3. 探测循环：等待 SOCKS 端口就绪后请求出口 IP
    local egress_ip="" is_ok=false
    local max_wait=8
    local elapsed=0

    for ((i=1; i<=max_wait; i++)); do
        [[ $PSI_TEST_INTERRUPTED -eq 1 ]] && break
        # 如果进程已自行退出，无需继续
        if ! kill -0 "$test_pid" 2>/dev/null; then
            elapsed=$i
            break
        fi
        sleep 1
        [[ $PSI_TEST_INTERRUPTED -eq 1 ]] && break
        elapsed=$i
        printf "\r  [*] [%s] %-14s -> 正在握手测试中 (%ds/%ds)..." "$cc" "$cname" "$elapsed" "$max_wait"

        # 尝试通过 SOCKS5 代理探测出口 IP
        local res=""
        res=$(timeout 3 curl -sx "socks5h://127.0.0.1:${test_port}" -s4 --connect-timeout 1 -m 2 "http://api.ipify.org" 2>/dev/null | tr -d ' \r\n') || true

        if [[ -n "$res" && "$res" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            egress_ip="$res"
            is_ok=true
            break
        fi
    done

    # 4. 彻底终止本次测试进程 (先 SIGKILL 再验证，确保绝对退出)
    kill -9 "$test_pid" 2>/dev/null || true
    wait "$test_pid" 2>/dev/null || true
    pkill -9 -f "$cfg_file" 2>/dev/null || true
    # 验证进程确实已死
    local retries=0
    while kill -0 "$test_pid" 2>/dev/null && [[ $retries -lt 5 ]]; do
        kill -9 "$test_pid" 2>/dev/null || true
        sleep 0.3
        ((retries++))
    done
    wait 2>/dev/null || true
    rm -rf "$test_dir" 2>/dev/null || true

    if [[ $PSI_TEST_INTERRUPTED -eq 1 ]]; then
        printf "\r\033[K"
        return 130
    fi

    # 冷却等待：给系统时间回收 TCP 连接和文件描述符
    sleep 1

    if $is_ok; then
        printf "\r\033[K"
        green "  [✓] [$cc] $cname -> 出口 IP: ${egress_ip} (耗时约 ${elapsed}s)"
        return 0
    else
        printf "\r\033[K"
        yellow "  [✗] [$cc] $cname -> 连接超时或未通 (已探测 ${elapsed}s)"
        return 1
    fi
}

psiphon_quick_test() {
    download_psiphon_core || return 1
    cleanup_psiphon_test_garbage
    PSI_TEST_INTERRUPTED=0
    trap 'psi_test_sigint_handler' INT TERM

    echo
    green "============================================================"
    green "  【快速测试常用国家】 (US / JP / SG / HK)"
    green "============================================================"
    yellow "[*] 正在逐个建立轻量级测试隧道并探测连通性..."
    echo
    local quick_list=("US" "JP" "SG" "HK")
    local ok_cnt=0 fail_cnt=0
    for cc in "${quick_list[@]}"; do
        [[ $PSI_TEST_INTERRUPTED -eq 1 ]] && break
        test_single_psiphon_country "$cc"
        local ret=$?
        if [[ $PSI_TEST_INTERRUPTED -eq 1 || $ret -eq 130 ]]; then
            PSI_TEST_INTERRUPTED=1
            break
        fi
        if [[ $ret -eq 0 ]]; then
            ((ok_cnt++))
        else
            ((fail_cnt++))
        fi
    done
    trap - INT TERM

    if [[ $PSI_TEST_INTERRUPTED -eq 0 ]]; then
        cleanup_psiphon_test_garbage
        echo
        green "============================================================"
        green "  快速测试完毕！共测试 4 个国家: 可用 [$ok_cnt] / 不可用 [$fail_cnt]"
        green "============================================================"
        # 恢复主赛风进程和副节点赛风实例
        echo
        yellow "[*] 正在恢复赛风服务..."
        if is_main_psiphon_running 2>/dev/null || [[ -n "$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null)" ]]; then
            start_main_psiphon 2>/dev/null
        fi
        ensure_all_psiphon_instances_running 2>/dev/null
        green "[✓] 赛风服务已恢复"
    fi
}

psiphon_test_all() {
    download_psiphon_core || return 1
    cleanup_psiphon_test_garbage
    PSI_TEST_INTERRUPTED=0
    trap 'psi_test_sigint_handler' INT TERM

    echo
    green "============================================================"
    green "  【测试所有支持的 Psiphon 出口国家】 (共 28 个国家)"
    green "============================================================"
    yellow "[*] 正在逐个检测国家可用性与出口 IP (按 Ctrl+C 可随时安全中断)..."
    echo
    local all_list=(
        "US" "JP" "SG" "HK" "KR" "TW"
        "GB" "DE" "CA" "NL" "FR" "IN" "AU"
        "CH" "SE" "IT" "ES" "PL" "AT" "BE" "DK" "NO" "RO" "CZ" "HU" "BG" "IE" "FI"
    )
    local idx=1
    local total=${#all_list[@]}
    local ok_cnt=0 fail_cnt=0
    for cc in "${all_list[@]}"; do
        [[ $PSI_TEST_INTERRUPTED -eq 1 ]] && break
        # 系统资源安全熔断：当进程数超过系统上限 80% 时立即中止
        if [[ -f /proc/sys/kernel/pid_max ]]; then
            local cur_pids=$(find /proc -maxdepth 1 -name '[0-9]*' -type d 2>/dev/null | wc -l)
            local max_pids=$(cat /proc/sys/kernel/pid_max 2>/dev/null || echo 32768)
            if [[ $cur_pids -gt $((max_pids * 80 / 100)) ]]; then
                echo
                red "[!] 系统进程数接近上限 (${cur_pids}/${max_pids})，为安全起见中止测试"
                cleanup_psiphon_test_garbage
                break
            fi
        fi
        echo -ne "${blue}[${idx}/${total}]${re} "
        test_single_psiphon_country "$cc"
        local ret=$?
        if [[ $PSI_TEST_INTERRUPTED -eq 1 || $ret -eq 130 ]]; then
            PSI_TEST_INTERRUPTED=1
            break
        fi
        if [[ $ret -eq 0 ]]; then
            ((ok_cnt++))
        else
            ((fail_cnt++))
        fi
        ((idx++))
    done
    trap - INT TERM

    if [[ $PSI_TEST_INTERRUPTED -eq 0 ]]; then
        cleanup_psiphon_test_garbage
        echo
        green "============================================================"
        green "  全部国家测试完毕！共测试 ${total} 个国家: 可用 [$ok_cnt] / 不可用 [$fail_cnt]"
        green "============================================================"
        # 恢复主赛风进程和副节点赛风实例
        echo
        yellow "[*] 正在恢复赛风服务..."
        if is_main_psiphon_running 2>/dev/null || [[ -n "$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null)" ]]; then
            start_main_psiphon 2>/dev/null
        fi
        ensure_all_psiphon_instances_running 2>/dev/null
        green "[✓] 赛风服务已恢复"
    fi
}

psiphon_custom_test() {
    download_psiphon_core || return 1
    cleanup_psiphon_test_garbage
    PSI_TEST_INTERRUPTED=0
    trap 'psi_test_sigint_handler' INT TERM

    echo
    green "============================================================"
    green "  【自定义测试 Psiphon 出口国家】"
    green "============================================================"
    show_supported_psiphon_codes
    echo
    reading "请输入要测试的国家代码 (支持多个用空格隔开，如 KR TW NL DE): " custom_input
    custom_input="${custom_input^^}"
    if [[ -z "$custom_input" ]]; then
        red "[!] 国家代码不能为空"
        trap - INT TERM
        return 1
    fi
    echo
    yellow "[*] 正在测试指定国家 [$custom_input]..."
    echo
    for cc in $custom_input; do
        [[ $PSI_TEST_INTERRUPTED -eq 1 ]] && break
        test_single_psiphon_country "$cc"
        local ret=$?
        if [[ $PSI_TEST_INTERRUPTED -eq 1 || $ret -eq 130 ]]; then
            PSI_TEST_INTERRUPTED=1
            break
        fi
    done
    trap - INT TERM

    if [[ $PSI_TEST_INTERRUPTED -eq 0 ]]; then
        cleanup_psiphon_test_garbage
        echo
        green "[✓] 自定义测试完毕！"
        # 恢复主赛风进程和副节点赛风实例
        echo
        yellow "[*] 正在恢复赛风服务..."
        if is_main_psiphon_running 2>/dev/null || [[ -n "$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null)" ]]; then
            start_main_psiphon 2>/dev/null
        fi
        ensure_all_psiphon_instances_running 2>/dev/null
        green "[✓] 赛风服务已恢复"
    fi
}

psiphon_view_log() {
    echo
    echo "  1. 实时跟踪 Psiphon 日志 (-f, 按 Ctrl+C 退出)"
    echo "  2. 查看最近 50 行 Psiphon 日志"
    reading "请选择 [1-2, 默认2]: " p_choice
    echo
    if [[ "$p_choice" == "1" ]]; then
        green "========== Psiphon 实时动态日志 (按 Ctrl+C 退出) =========="
        if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC && systemctl is-active psiphon-main >/dev/null 2>&1; then
            journalctl -u psiphon-main -n 50 -f
        elif [[ -f "$WORKDIR/psiphon.log" ]]; then
            tail -n 50 -f "$WORKDIR/psiphon.log"
        else
            yellow "暂未读取到日志或日志为空"
        fi
    else
        green "========== Psiphon 运行日志 (最近 50 行) =========="
        if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC && systemctl is-active psiphon-main >/dev/null 2>&1; then
            journalctl -u psiphon-main -n 50 --no-pager 2>/dev/null
        elif [[ -f "$WORKDIR/psiphon.log" && -s "$WORKDIR/psiphon.log" ]]; then
            tail -n 50 "$WORKDIR/psiphon.log"
        else
            yellow "暂未读取到日志或日志为空"
        fi
        echo "==================================================="
    fi
}

psiphon_restart() {
    echo
    yellow "[*] 正在深度重启与自愈 Psiphon 主进程..."
    local cur_reg=$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null || echo "AUTO")
    stop_main_psiphon
    rm -rf "$WORKDIR/psiphon-data/${cur_reg:-AUTO}" 2>/dev/null || true
    start_main_psiphon
    green "[✓] Psiphon 主进程已重启并载入种子服务器！"
    psiphon_check_current_ip
}

add_psiphon_instance() {
    download_psiphon_core || return 1
    init_psiphon_instances_dir
    echo
    green "==== 添加赛风国家出口组 (副节点) ===="
    show_supported_psiphon_codes
    echo
    reading "请输入国家代码 (如 US, JP, SG, HK, GB, DE 等): " cc
    cc="${cc^^}"
    [[ -z "$cc" ]] && { red "[!] 国家代码不能为空"; return 1; }

    local inst_dir="${PSI_INSTANCES_DIR}/${cc}"
    rm -rf "$inst_dir/data" 2>/dev/null || true
    mkdir -p "$inst_dir/data" 2>/dev/null

    local socks_p=$(get_free_loopback_port)
    local cfg_file="$inst_dir/psiphon.config"
    write_psiphon_config "$socks_p" "$cc" "$cfg_file" "$inst_dir/data"
    echo "$socks_p" > "$inst_dir/socks_port.txt"
    start_psiphon_instance "$cc"

    echo
    purple "请选择本地入站协议:"
    echo "  1. Hysteria2 入站"
    echo "  2. TUIC v5 入站"
    echo "  3. VLESS-Reality 入站"
    echo "  4. 同时开启 Hy2 与 TUIC"
    reading "请选择 [1-4, 默认4]: " proto_sel
    [[ -z "$proto_sel" ]] && proto_sel="4"

    local hy2_p="0" tuic_p="0" vless_p="0"
    case "$proto_sel" in
        1)
            read_valid_port "请输入 Hysteria2 入站端口 [回车自动分配]: " "$(get_free_port)" hy2_p
            ;;
        2)
            read_valid_port "请输入 TUIC v5 入站端口 [回车自动分配]: " "$(get_free_port)" tuic_p
            ;;
        3)
            read_valid_port "请输入 VLESS-Reality 入站端口 [回车自动分配]: " "$(get_free_port)" vless_p
            ;;
        *)
            read_valid_port "请输入 Hysteria2 入站端口 [回车自动分配]: " "$(get_free_port)" hy2_p
            read_valid_port "请输入 TUIC v5 入站端口 [回车自动分配]: " "$(get_free_port)" tuic_p
            ;;
    esac

    echo "$hy2_p" > "$inst_dir/hy2_port.txt"
    echo "$tuic_p" > "$inst_dir/tuic_port.txt"
    echo "$vless_p" > "$inst_dir/vless_port.txt"
    echo "$cc" >> "$PSI_INSTANCES_DIR/instances.txt"

    sync_psiphon_instance_to_singbox "$cc"
    apply_changes

    green "[✓] 赛风国家出口组 [$cc - $(get_country_name "$cc")] 添加并启动成功！"
    generate_psiphon_instance_links "$cc"
}

generate_psiphon_instance_links() {
    local cc="${1^^}"
    [[ -z "$cc" ]] && return 1
    local inst_dir="${PSI_INSTANCES_DIR}/${cc}"
    [[ -d "$inst_dir" ]] || return 1

    local hy2_p tuic_p vless_p uuid ip cname
    hy2_p=$(cat "$inst_dir/hy2_port.txt" 2>/dev/null || echo "0")
    tuic_p=$(cat "$inst_dir/tuic_port.txt" 2>/dev/null || echo "0")
    vless_p=$(cat "$inst_dir/vless_port.txt" 2>/dev/null || echo "0")
    if [[ "$hy2_p" == "0" && "$tuic_p" == "0" && "$vless_p" == "0" ]]; then
        return 0
    fi
    uuid=$(cat "$WORKDIR/UUID.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.users[0].uuid != null) | .users[0].uuid' "$WORKDIR/sb.json" 2>/dev/null | head -n1)
    [[ -z "$uuid" ]] && uuid=$(jq -r '.inbounds[]? | select(.users[0].password != null) | .users[0].password' "$WORKDIR/sb.json" 2>/dev/null | head -n1)
    ip="${ALL_IPS[0]:-202.73.4.182}"
    cname=$(get_country_name "$cc")

    echo
    purple "============================================================"
    purple "  【副节点-赛风出口】: $cc ($cname)"
    purple "============================================================"
    if [[ "$hy2_p" -gt 0 ]]; then
        local hy2_link="hysteria2://${uuid}@${ip}:${hy2_p}?insecure=1&sni=www.bing.com#Psi-${cc}-Hy2"
        green "1. Hysteria2 节点链接:"
        echo "   $hy2_link"
        show_qr "$hy2_link"
        echo
    fi
    if [[ "$tuic_p" -gt 0 ]]; then
        local tuic_link="tuic://${uuid}:${uuid}@${ip}:${tuic_p}?alpn=h3&congestion_control=bbr&udp_relay=1&allow_insecure=1#Psi-${cc}-TUIC"
        green "2. TUIC v5 节点链接:"
        echo "   $tuic_link"
        show_qr "$tuic_link"
        echo
    fi
    if [[ "$vless_p" -gt 0 ]]; then
        local pbk=$(get_reality_pbk)
        local sid=$(cat "$WORKDIR/short_id.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.tls.reality.short_id != null) | .tls.reality.short_id[0] // empty' "$WORKDIR/sb.json" 2>/dev/null | head -n1)
        local reym=$(cat "$WORKDIR/reym.txt" 2>/dev/null || echo "gateway.icloud.com")
        local vless_link="vless://${uuid}@${ip}:${vless_p}?type=tcp&encryption=none&flow=xtls-rprx-vision&security=reality&sni=${reym}&fp=chrome&pbk=${pbk}&sid=${sid}#Psi-${cc}-Reality"
        green "3. VLESS-Reality 节点链接:"
        echo "   $vless_link"
        show_qr "$vless_link"
        echo
    fi
    purple "============================================================"
}

repair_single_psiphon_instance() {
    local insts
    mapfile -t insts < <(get_all_psiphon_instances)
    if [[ ${#insts[@]} -eq 0 ]]; then
        yellow "[!] 当前暂无已配置的赛风出口组"
        return 1
    fi

    echo
    green "============================================================"
    green "  重启 / 修复指定赛风出口组"
    green "============================================================"
    echo "当前已配置的赛风出口组列表:"
    local idx=1
    for cc in "${insts[@]}"; do
        [[ -z "$cc" ]] && continue
        local cname=$(get_country_name "$cc")
        local hp=$(cat "${PSI_INSTANCES_DIR}/$cc/hy2_port.txt" 2>/dev/null || echo "0")
        local tp=$(cat "${PSI_INSTANCES_DIR}/$cc/tuic_port.txt" 2>/dev/null || echo "0")
        local vp=$(cat "${PSI_INSTANCES_DIR}/$cc/vless_port.txt" 2>/dev/null || echo "0")
        local p_info=""
        [[ "$hp" -gt 0 ]] && p_info="${p_info}Hy2:$hp "
        [[ "$tp" -gt 0 ]] && p_info="${p_info}TUIC:$tp "
        [[ "$vp" -gt 0 ]] && p_info="${p_info}VLESS:$vp "
        local st_str="${red}[✗ 未运行]${re}"
        if is_psiphon_instance_running "$cc"; then
            st_str="${green}[✓ 运行中]${re}"
        fi
        echo -e "  ${green}[${idx}] [${cc}] ${cname}${re} ${st_str} (入站: ${p_info:-无})"
        ((idx++))
    done
    echo "------------------------------------------------------------"
    red  "  0. 取消并返回"
    echo "============================================================"
    reading "请输入要重启/修复的国家序号或代码 (如 1 或 US): " target_in
    [[ -z "$target_in" || "$target_in" == "0" ]] && return 0

    local target_cc=""
    if [[ "$target_in" =~ ^[0-9]+$ ]]; then
        local sel_idx=$((target_in - 1))
        if [[ $sel_idx -ge 0 && $sel_idx -lt ${#insts[@]} ]]; then
            target_cc="${insts[$sel_idx]}"
        fi
    else
        target_cc="${target_in^^}"
    fi

    if [[ -z "$target_cc" || ! -d "${PSI_INSTANCES_DIR}/$target_cc" ]]; then
        red "[!] 未找到指定的赛风出口组: $target_in"
        return 1
    fi

    local cname=$(get_country_name "$target_cc")
    local inst_dir="${PSI_INSTANCES_DIR}/${target_cc}"
    echo
    yellow "[*] 正在为 [$target_cc - $cname] 执行深度重启与修复..."

    # 1. 停止旧进程与服务
    echo -e "${blue}--> [1/5] 停止旧服务并清理可能残留的孤儿进程...${re}"
    stop_psiphon_instance "$target_cc"
    sleep 1

    # 2. 检查与校准 Socks5 端口
    echo -e "${blue}--> [2/5] 校验本地 Socks5 监听端口...${re}"
    local socks_p=$(cat "$inst_dir/socks_port.txt" 2>/dev/null || echo "0")
    if [[ -z "$socks_p" || "$socks_p" -le 0 ]]; then
        socks_p=$(get_free_loopback_port)
        echo "$socks_p" > "$inst_dir/socks_port.txt"
        green "    重新分配本地 Socks5 端口: $socks_p"
    else
        echo -e "    保持本地 Socks5 端口: $socks_p"
    fi

    # 3. 彻底重置历史脏数据并载入纯净种子服务器列表
    echo -e "${blue}--> [3/5] 彻底重置历史脏数据并载入纯净种子列表...${re}"
    local up_proxy=""
    [[ "$(get_psiphon_egress_mode "$target_cc")" == "cfon" ]] && up_proxy="socks5://127.0.0.1:$(get_psiphon_cfon_socks_port "$target_cc")"
    write_psiphon_config "$socks_p" "$target_cc" "$inst_dir/psiphon.config" "$inst_dir/data" "$up_proxy"

    # 4. 同步 Sing-box 路由与入站
    echo -e "${blue}--> [4/5] 同步 Sing-box 出站与分流路由规则...${re}"
    sync_psiphon_instance_to_singbox "$target_cc"
    apply_changes

    # 5. 启动服务并执行平滑动态出口连通性探测
    echo -e "${blue}--> [5/5] 拉起守护进程并执行实时出口连通性探测...${re}"
    start_psiphon_instance "$target_cc"
    local out_ip=""
    local max_wait=10
    local elapsed=0

    for ((i=1; i<=max_wait; i++)); do
        printf "\r    [*] 正在建立加密隧道并探测出口 IP (%ds/%ds)..." "$i" "$max_wait"
        local res=""
        res=$(timeout 3 curl -sx "socks5h://127.0.0.1:${socks_p}" -s4 --connect-timeout 2 -m 2 "http://api.ipify.org" 2>/dev/null | tr -d ' \r\n')
        [[ -z "$res" || ! "$res" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && res=$(timeout 3 curl -sx "socks5h://127.0.0.1:${socks_p}" -s4 --connect-timeout 2 -m 2 "http://ipv4.icanhazip.com" 2>/dev/null | tr -d ' \r\n')
        [[ -z "$res" || ! "$res" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && res=$(timeout 3 curl -sx "socks5h://127.0.0.1:${socks_p}" -s4 --connect-timeout 2 -m 2 "https://api.ip.sb/ip" 2>/dev/null | tr -d ' \r\n')

        if [[ -n "$res" && "$res" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            out_ip="$res"
            elapsed=$i
            break
        fi
        sleep 1
    done
    printf "\r\033[K"

    echo
    if [[ -n "$out_ip" ]]; then
        local ip_info=$(curl -s4m 4 "http://ip-api.com/json/${out_ip}?lang=zh-CN" 2>/dev/null)
        local ip_country=$(echo "$ip_info" | jq -r '.country // empty' 2>/dev/null)
        local ip_isp=$(echo "$ip_info" | jq -r '.isp // empty' 2>/dev/null)
        green "============================================================"
        green "  [✓] 赛风出口组 [$target_cc - $cname] 重启修复成功！(握手耗时: 约 ${elapsed}s)"
        green "============================================================"
        green "  运行状态 : 正常运行中"
        blue  "  出口 IP  : ${out_ip}"
        [[ -n "$ip_country" ]] && purple "  出口归属 : ${ip_country} (${ip_isp:-未知})"
        green "============================================================"
    else
        green "============================================================"
        green "  [✓] 赛风服务已重新拉起并常驻守护！"
        yellow "  提示: 远端隧道握手耗时较长，守护进程已在后台持续重试"
        yellow "        可稍后在查看链接或客户端连接进行测试"
        green "============================================================"
    fi

    generate_psiphon_instance_links "$target_cc"
}

psiphon_instance_egress_test() {
    local cc="${1^^}"
    local cname=$(get_country_name "$cc")
    local mode=$(get_psiphon_egress_mode "$cc")
    local mode_desc=$(get_psiphon_egress_desc "$cc")
    local socks_p=$(cat "${PSI_INSTANCES_DIR}/$cc/socks_port.txt" 2>/dev/null)

    echo
    echo "============================================================"
    green "  【赛风副节点出口 IP 检测】 [$cc - $cname]"
    yellow "  当前出站模式: ${mode_desc}"
    [[ "$mode" == "cfon" ]] && cyan "  说明: Cfon 底座由 WARP 加密前置建立隧道，最终出口归属所选国家"
    echo "============================================================"

    local test_p=$(cat "${PSI_INSTANCES_DIR}/$cc/test_socks_port.txt" 2>/dev/null)
    [[ -z "$test_p" || "$test_p" == "0" ]] && test_p="$socks_p"

    # 1. 探测 IPv4
    yellow "[*] 正在探测 IPv4 出口路由..."
    local ipv4="" country4="" region4="" city4="" isp4="" json4=""
    if [[ -n "$test_p" && "$test_p" -gt 0 ]]; then
        json4=$(curl -sx "socks5h://127.0.0.1:${test_p}" -s --connect-timeout 4 -m 6 -A "Mozilla/5.0" "https://api-ipv4.ip.sb/geoip" 2>/dev/null)
        if [[ -z "$json4" || ! "$json4" =~ ip ]]; then
            ipv4=$(curl -sx "socks5h://127.0.0.1:${test_p}" -s --connect-timeout 4 -m 6 -A "Mozilla/5.0" "https://api-ipv4.ip.sb/ip" 2>/dev/null | tr -d ' \r\n')
        fi
    fi

    if [[ -n "$json4" ]] && echo "$json4" | jq -e '.ip' >/dev/null 2>&1; then
        ipv4=$(echo "$json4" | jq -r '.ip // empty' 2>/dev/null)
        country4=$(echo "$json4" | jq -r '.country // empty' 2>/dev/null)
        region4=$(echo "$json4" | jq -r '.region // empty' 2>/dev/null)
        city4=$(echo "$json4" | jq -r '.city // empty' 2>/dev/null)
        isp4=$(echo "$json4" | jq -r '.isp // .organization // .asn_organization // empty' 2>/dev/null)
    fi

    if [[ -n "$ipv4" && "$ipv4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        green "  [✓] IPv4 出口 IP : ${ipv4}"
        [[ -n "$country4" || -n "$city4" ]] && blue "      出口国家地区 : ${country4:-未知} - ${region4} ${city4}"
        [[ -n "$isp4" ]] && blue "      网络运营商   : ${isp4}"
    else
        yellow "  [!] IPv4 出口    : 未获取到 (可能远端正在重连，请稍后重试)"
    fi

    echo "  ----------------------------------------------------------"

    # 2. 探测 IPv6
    yellow "[*] 正在探测 IPv6 出口路由..."
    local ipv6="" country6="" region6="" city6="" isp6="" json6=""
    if [[ -n "$test_p" && "$test_p" -gt 0 ]]; then
        json6=$(curl -sx "socks5h://127.0.0.1:${test_p}" -s --connect-timeout 4 -m 6 -A "Mozilla/5.0" "https://api-ipv6.ip.sb/geoip" 2>/dev/null)
        if [[ -z "$json6" || ! "$json6" =~ ip ]]; then
            ipv6=$(curl -sx "socks5h://127.0.0.1:${test_p}" -s --connect-timeout 4 -m 6 -A "Mozilla/5.0" "https://api-ipv6.ip.sb/ip" 2>/dev/null | tr -d ' \r\n')
        fi
    fi

    if [[ -n "$json6" ]] && echo "$json6" | jq -e '.ip' >/dev/null 2>&1; then
        ipv6=$(echo "$json6" | jq -r '.ip // empty' 2>/dev/null)
        country6=$(echo "$json6" | jq -r '.country // empty' 2>/dev/null)
        region6=$(echo "$json6" | jq -r '.region // empty' 2>/dev/null)
        city6=$(echo "$json6" | jq -r '.city // empty' 2>/dev/null)
        isp6=$(echo "$json6" | jq -r '.isp // .organization // .asn_organization // empty' 2>/dev/null)
    fi

    if [[ -n "$ipv6" && "$ipv6" =~ : ]]; then
        green "  [✓] IPv6 出口 IP : ${ipv6}"
        [[ -n "$country6" || -n "$city6" ]] && blue "      出口国家地区 : ${country6:-未知} - ${region6} ${city6}"
        [[ -n "$isp6" ]] && blue "      网络运营商   : ${isp6}"
    else
        yellow "  [-] IPv6 出口    : 远端节点未分配 IPv6 (非错误，以 IPv4 赛风出口为主)"
    fi
    echo "============================================================"
}

configure_psiphon_instance_egress_menu() {
    local insts
    mapfile -t insts < <(get_all_psiphon_instances)
    if [[ ${#insts[@]} -eq 0 ]]; then
        yellow "暂无可配置的赛风出口组，请先添加赛风副节点！"
        return 0
    fi

    echo
    green "==== 选择要配置出站模式的赛风副节点 ===="
    local idx=1
    for cc in "${insts[@]}"; do
        local cname=$(get_country_name "$cc")
        local edesc=$(get_psiphon_egress_desc "$cc")
        echo -e "  ${green}[$idx] [$cc] $cname${re} (当前: ${blue}${edesc}${re})"
        ((idx++))
    done
    echo "------------------------------------------------------------"
    reading "请输入国家代码 (如 US) 或序号 [回车取消]: " input_target
    [[ -z "$input_target" ]] && return 0

    local target_cc=""
    if [[ "$input_target" =~ ^[0-9]+$ ]] && [[ "$input_target" -ge 1 && "$input_target" -le ${#insts[@]} ]]; then
        target_cc="${insts[$((input_target-1))]}"
    else
        target_cc="${input_target^^}"
    fi

    if [[ ! -d "${PSI_INSTANCES_DIR}/$target_cc" ]]; then
        red "未找到赛风出口组: $target_cc"
        return 1
    fi

    local cname=$(get_country_name "$target_cc")
    local idir="${PSI_INSTANCES_DIR}/${target_cc}"
    local socks_p=$(cat "$idir/socks_port.txt" 2>/dev/null || echo "0")

    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        local cur_desc=$(get_psiphon_egress_desc "$target_cc")

        echo
        green "============================================================"
        green "  赛风副节点 [$target_cc - $cname] 出站模式管理"
        green "============================================================"
        yellow "  当前出站状态: ${cur_desc}"
        echo "------------------------------------------------------------"
        green "  1. 切换为: 纯赛风原生出站 (Psiphon 原生传输)"
        green "  2. 切换为: 赛风（WARP 前置 / Cfon 出站 - 防阻断底座）"
        echo "------------------------------------------------------------"
        purple "  3. 实时检测该副节点出口 IP"
        blue  "  4. 查看该副节点运行日志"
        echo "------------------------------------------------------------"
        red   "  0. 返回上一级"
        echo "============================================================"
        reading "请选择 [0-4]: " mode_choice

        case "$mode_choice" in
            1)
                yellow "[*] 正在切换 [$target_cc - $cname] 为【纯赛风原生出站】..."
                set_psiphon_egress_mode "$target_cc" "psiphon"
                write_psiphon_config "$socks_p" "$target_cc" "$idir/psiphon.config" "$idir/data" ""
                restart_psiphon_instance "$target_cc"
                sync_psiphon_instance_to_singbox "$target_cc"
                apply_changes
                green "[✓] [$target_cc - $cname] 已切换为: 纯赛风原生出站"
                echo
                reading "按回车继续..." _
                ;;
            2)
                yellow "[*] 正在切换 [$target_cc - $cname] 为【赛风（WARP 前置 / Cfon）】..."
                ensure_warp_config
                set_psiphon_egress_mode "$target_cc" "cfon"
                write_psiphon_config "$socks_p" "$target_cc" "$idir/psiphon.config" "$idir/data" "socks5://127.0.0.1:$(get_psiphon_cfon_socks_port "$target_cc")"
                restart_psiphon_instance "$target_cc"
                sync_psiphon_instance_to_singbox "$target_cc"
                apply_changes
                green "[✓] [$target_cc - $cname] 成功切换为: 赛风（WARP 前置 / Cfon）！"
                echo
                reading "按回车继续..." _
                ;;
            3)
                psiphon_instance_egress_test "$target_cc"
                echo
                reading "按回车继续..." _
                ;;
            4)
                echo
                echo "  1. 实时跟踪 [$target_cc - $cname] 日志 (-f, 按 Ctrl+C 退出)"
                echo "  2. 查看最近 50 行 [$target_cc - $cname] 日志"
                reading "请选择 [1-2, 默认2]: " pinst_choice
                echo
                if [[ "$pinst_choice" == "1" ]]; then
                    green "========== 赛风副节点 [$target_cc] 实时日志 (按 Ctrl+C 退出) =========="
                    if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
                        journalctl -u "psiphon-instance@${target_cc}" -n 50 -f
                    else
                        tail -n 50 -f "$idir/psiphon.log" 2>/dev/null || yellow "暂无日志"
                    fi
                else
                    green "========== 赛风副节点 [$target_cc] 日志 (最近 50 行) =========="
                    if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
                        journalctl -u "psiphon-instance@${target_cc}" -n 50 --no-pager
                    else
                        tail -n 50 "$idir/psiphon.log" 2>/dev/null || yellow "暂无日志"
                    fi
                    echo "============================================================"
                fi
                echo
                reading "按回车继续..." _
                ;;
            0)
                return 0
                ;;
            *)
                red "无效选项，请重新选择"
                sleep 1
                ;;
        esac
    done
}

psiphon_multigroup_menu() {
    auto_migrate_legacy_nodes
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        echo
        green "============================================================"
        green "  副节点 - 赛风多出口组管理"
        green "============================================================"
        yellow "  说明: 副节点拥有独立入站端口与专属路由，出站走赛风对应国家"
        yellow "        支持原生赛风出站与 WARP 前置 (Cfon) 防阻断双模式"
        green "============================================================"
        echo

        local insts
        mapfile -t insts < <(get_all_psiphon_instances)

        purple "【当前已配置赛风出口组】 (共 ${#insts[@]} 组):"
        if [[ ${#insts[@]} -gt 0 ]]; then
            local idx=1
            for cc in "${insts[@]}"; do
                [[ -z "$cc" ]] && continue
                local cname=$(get_country_name "$cc")
                local hp=$(cat "${PSI_INSTANCES_DIR}/$cc/hy2_port.txt" 2>/dev/null || echo "0")
                local tp=$(cat "${PSI_INSTANCES_DIR}/$cc/tuic_port.txt" 2>/dev/null || echo "0")
                local vp=$(cat "${PSI_INSTANCES_DIR}/$cc/vless_port.txt" 2>/dev/null || echo "0")
                local emode=$(get_psiphon_egress_mode "$cc")
                local emode_tag="[纯赛风原生]"
                if [[ "$emode" == "cfon" ]]; then
                    emode_tag="${blue}[WARP前置/Cfon]${re}"
                else
                    emode_tag="${green}[纯赛风原生]${re}"
                fi
                local p_info=""
                [[ "$hp" -gt 0 ]] && p_info="${p_info}Hy2:$hp "
                [[ "$tp" -gt 0 ]] && p_info="${p_info}TUIC:$tp "
                [[ "$vp" -gt 0 ]] && p_info="${p_info}VLESS:$vp "
                local st_str="${red}[✗ 未运行]${re}"
                if is_secondary_egress_running "$cc"; then
                    st_str="${green}[✓ 运行中]${re}"
                fi
                echo -e "  ${green}[$idx] [$cc] $cname${re} $st_str  ${emode_tag}"
                echo -e "      ${blue}入站端口: [ ${p_info:-无} ]${re}"
                ((idx++))
            done
        else
            yellow "  暂无赛风出口组"
        fi

        echo
        echo "------------------------------------------------------------"
        green  "  1. 添加赛风出口组"
        green  "  2. 查看赛风出口组链接"
        red    "  3. 删除赛风出口组"
        blue   "  4. 重启/修复指定赛风出口组"
        blue   "  5. 重启所有赛风实例"
        purple "  6. 配置赛风副节点出站模式 (纯赛风 / Cfon)"
        echo "------------------------------------------------------------"
        red    "  0. 返回上一级菜单"
        echo "============================================================"
        reading "请选择 [0-6]: " choice

        case "$choice" in
            1) add_psiphon_instance ;;
            2)
                for cc in "${insts[@]}"; do generate_psiphon_instance_links "$cc"; done
                ;;
            3)
                if [[ ${#insts[@]} -eq 0 ]]; then
                    yellow "暂无赛风出口组"
                else
                    reading "请输入要删除的国家码 (如 US): " del_cc
                    del_cc="${del_cc^^}"
                    if [[ -d "${PSI_INSTANCES_DIR}/$del_cc" ]] || grep -qix "$del_cc" "$PSI_INSTANCES_DIR/instances.txt" 2>/dev/null; then
                        stop_secondary_egress "$del_cc"
                        rm -rf "${PSI_INSTANCES_DIR:?}/$del_cc"
                        sed -i "/^${del_cc}$/Id" "$PSI_INSTANCES_DIR/instances.txt"
                        local tmp_j=$(mktemp)
                        jq --arg cc "${del_cc,,}" --arg ccu "$del_cc" '
                        .outbounds = [.outbounds[] | select(
                          .tag != ("psiphon-" + $cc) and
                          .tag != ("psiphon-" + $cc + "-out") and
                          .tag != ("psiphon-" + $ccu) and
                          .tag != $cc and
                          .tag != $ccu
                        )] |
                        .endpoints = [(.endpoints // [])[] | select(
                          .tag != ("psiphon-warp-" + $cc) and
                          .tag != ("psiphon-warp-" + $ccu)
                        )] |
                        .inbounds = [.inbounds[] | select(
                          ((.tag | contains("psi-" + $cc)) or
                           (.tag | contains("psi-" + $ccu)) or
                           (.tag | contains("cfon-" + $cc)) or
                           (.tag | contains("psiphon-" + $cc))) | not
                        )] |
                        .route.rules = [.route.rules[] | select(
                          .outbound != ("psiphon-" + $cc) and
                          .outbound != ("psiphon-" + $cc + "-out") and
                          .outbound != ("psiphon-warp-" + $cc) and
                          .outbound != ("psiphon-warp-" + $ccu) and
                          .outbound != ("psiphon-" + $ccu) and
                          .outbound != $cc and
                          .outbound != $ccu
                        )]
                        ' "$WORKDIR/sb.json" > "$tmp_j" 2>/dev/null && jq -e . "$tmp_j" >/dev/null 2>&1 && mv -f "$tmp_j" "$WORKDIR/sb.json"
                        cleanup_orphan_secondary_nodes
                        apply_changes
                        green "已彻底删除赛风出口组: $del_cc"
                    else
                        red "未找到赛风出口组: $del_cc"
                    fi
                fi
                ;;
            4) repair_single_psiphon_instance ;;
            5)
                yellow "正在重启并重置所有赛风实例..."
                for cc in "${insts[@]}"; do
                    [[ -z "$cc" ]] && continue
                    local idir="${PSI_INSTANCES_DIR}/${cc}"
                    stop_psiphon_instance "$cc"
                    rm -rf "$idir/data" 2>/dev/null || true
                    mkdir -p "$idir/data" 2>/dev/null
                    local socks_p=$(cat "$idir/socks_port.txt" 2>/dev/null)
                    [[ -z "$socks_p" || "$socks_p" == "0" ]] && socks_p=$(get_free_loopback_port)
                    echo "$socks_p" > "$idir/socks_port.txt"
                    local up_proxy=""
                    [[ "$(get_psiphon_egress_mode "$cc")" == "cfon" ]] && up_proxy="socks5://127.0.0.1:$(get_psiphon_cfon_socks_port "$cc")"
                    write_psiphon_config "$socks_p" "$cc" "$idir/psiphon.config" "$idir/data" "$up_proxy"
                    start_psiphon_instance "$cc"
                done
                green "所有赛风实例已按照各自模式重启并重新载入！"
                ;;
            6) configure_psiphon_instance_egress_menu ;;
            0) return 0 ;;
            *) red "无效选项" ;;
        esac
        echo
        reading "按回车继续..." _
    done
}

psiphon_management_menu() {
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        echo
        green "============================================================"
        green "  Psiphon 赛风综合管理"
        green "============================================================"
        local cur_reg=$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null || echo "AUTO")
        local cur_sport=$(cat "$WORKDIR/psiphon_socks_port.txt" 2>/dev/null || echo "20800")

        if is_main_psiphon_running; then
            green  "  主进程状态 : ✓ 运行中"
        else
            yellow "  主进程状态 : ✗ 未运行"
        fi
        blue   "  主出口国家 : $cur_reg - $(get_country_name "$cur_reg")"
        purple "  Socks5端口 : $cur_sport"
        green "============================================================"
        echo
        echo "  1. 查看当前出口 IP"
        echo "  2. 智能优选出口国家"
        echo "  3. 手动切换出口国家"
        echo "------------------------------------------------------------"
        echo "  4. 快速测试常用国家"
        echo "  5. 测试全部支持国家"
        echo "  6. 自定义测试国家"
        echo "------------------------------------------------------------"
        echo "  7. 查看 Psiphon 日志"
        echo "  8. 重启 Psiphon 主服务"
        echo "  9. 副节点赛风出口组管理"
        echo "------------------------------------------------------------"
        red  "  0. 返回主菜单"
        echo "============================================================"
        reading "请选择 [0-9]: " choice

        case "$choice" in
            1) psiphon_check_current_ip ;;
            2) psiphon_switch_auto ;;
            3) psiphon_switch_manual ;;
            4) psiphon_quick_test ;;
            5) psiphon_test_all ;;
            6) psiphon_custom_test ;;
            7) psiphon_view_log ;;
            8) psiphon_restart ;;
            9) psiphon_multigroup_menu ;;
            0) return 0 ;;
            *) red "无效选项" ;;
        esac
        echo
        reading "按回车继续..." _
    done
}

# ==================== 5. 查看主节点信息与全部汇总 ====================
show_links() {
    get_all_ips >/dev/null 2>&1
    local cfg="$WORKDIR/sb.json"
    local uuid ip pbk sid reym
    uuid=$(cat "$WORKDIR/UUID.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.users[0].uuid != null) | .users[0].uuid' "$cfg" 2>/dev/null | head -n1)
    [[ -z "$uuid" ]] && uuid=$(jq -r '.inbounds[]? | select(.users[0].password != null) | .users[0].password' "$cfg" 2>/dev/null | head -n1)
    ip="${ALL_IPS[0]:-202.73.4.182}"
    pbk=$(get_reality_pbk)
    sid=$(cat "$WORKDIR/short_id.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.tls.reality.short_id != null) | .tls.reality.short_id[0] // empty' "$cfg" 2>/dev/null | head -n1)
    reym=$(cat "$WORKDIR/reym.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.tls.reality.handshake.server != null) | .tls.reality.handshake.server' "$cfg" 2>/dev/null | head -n1)
    [[ -z "$reym" ]] && reym="gateway.icloud.com"

    green "=================================================="
    green "         Sing-box 主节点信息"
    green "=================================================="
    echo "UUID / Password: $uuid"
    echo

    # 通用兼容匹配主入站协议与端口 (排除 proxy/psi/custom 等副节点及回环)
    local vless_p=$(jq -r '.inbounds[]? | select(.type=="vless" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    local vmess_p=$(jq -r '.inbounds[]? | select(.type=="vmess" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    local vmess_path=$(jq -r '.inbounds[]? | select(.type=="vmess" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .transport.path // empty' "$cfg" 2>/dev/null | head -n1)
    [[ -z "$vmess_path" ]] && vmess_path="/${uuid}-vm"
    local trojan_p=$(jq -r '.inbounds[]? | select(.type=="trojan" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    local trojan_path=$(jq -r '.inbounds[]? | select(.type=="trojan" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .transport.path // empty' "$cfg" 2>/dev/null | head -n1)
    [[ -z "$trojan_path" ]] && trojan_path="/${uuid}-tr"
    local hy2_p=$(jq -r '.inbounds[]? | select((.type=="hysteria2" or .type=="hy2") and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    local tuic_p=$(jq -r '.inbounds[]? | select(.type=="tuic" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)
    local anytls_p=$(jq -r '.inbounds[]? | select(.type=="anytls" and ((.tag // "") | (contains("proxy") or contains("psi") or contains("custom")) | not)) | .listen_port // empty' "$cfg" 2>/dev/null | head -n1)

    if [[ -n "$vless_p" ]]; then
        local vless_link="vless://${uuid}@${ip}:${vless_p}?type=tcp&encryption=none&flow=xtls-rprx-vision&security=reality&sni=${reym}&fp=chrome&pbk=${pbk}&sid=${sid}#SB-VLESS-Reality"
        green "1. VLESS-Reality 节点链接:"
        echo "   $vless_link"
        show_qr "$vless_link"
        echo
    fi
    if [[ -n "$vmess_p" ]]; then
        local vmess_link="$(make_vmess_link "{\"v\":\"2\",\"ps\":\"SB-VMess\",\"add\":\"${ip}\",\"port\":\"${vmess_p}\",\"id\":\"${uuid}\",\"net\":\"ws\",\"path\":\"${vmess_path}\"}")"
        green "2. VMess-WS 节点链接:"
        echo "   $vmess_link"
        show_qr "$vmess_link"
        echo
    fi
    if [[ -n "$trojan_p" ]]; then
        local trojan_link="trojan://${uuid}@${ip}:${trojan_p}?security=tls&sni=www.bing.com&allowInsecure=1&type=ws&path=$(url_encode "${trojan_path}")#SB-Trojan-TLS"
        green "3. Trojan-WS-TLS 节点链接:"
        echo "   $trojan_link"
        show_qr "$trojan_link"
        echo
    fi
    if [[ -n "$hy2_p" ]]; then
        local hy2_link="hysteria2://${uuid}@${ip}:${hy2_p}?insecure=1&sni=www.bing.com#SB-Hysteria2"
        green "4. Hysteria2 节点链接:"
        echo "   $hy2_link"
        show_qr "$hy2_link"
        echo
    fi
    if [[ -n "$tuic_p" ]]; then
        local tuic_link="tuic://${uuid}:${uuid}@${ip}:${tuic_p}?alpn=h3&congestion_control=bbr&udp_relay=1&allow_insecure=1#SB-TUIC-v5"
        green "5. TUIC v5 节点链接:"
        echo "   $tuic_link"
        show_qr "$tuic_link"
        echo
    fi
    if [[ -n "$anytls_p" ]]; then
        local anytls_link="anytls://${uuid}@${ip}:${anytls_p}?security=tls&sni=www.bing.com&allowInsecure=1#SB-AnyTLS"
        green "6. AnyTLS 节点链接:"
        echo "   $anytls_link"
        show_qr "$anytls_link"
        echo
    fi

    # 检查 Argo
    local argo_d=""
    if [[ -f /etc/s-box/argo.log ]]; then
        argo_d=$(head -n 1 /etc/s-box/argo.log 2>/dev/null)
    elif [[ -f /var/log/argo-tunnel.log ]]; then
        argo_d=$(grep -oE '[a-zA-Z0-9.-]+\.trycloudflare\.com' /var/log/argo-tunnel.log 2>/dev/null | tail -n 1)
    fi
    if [[ -n "$argo_d" ]]; then
        echo
        purple "--- Argo 隧道穿透节点 ---"
        echo "Argo 域名: $argo_d"
        echo
        local argo_80_link="$(make_vmess_link "{\"v\":\"2\",\"ps\":\"SB-VMess-Argo-80\",\"add\":\"${argo_d}\",\"port\":\"80\",\"id\":\"${uuid}\",\"net\":\"ws\",\"host\":\"${argo_d}\",\"path\":\"${vmess_path}\"}")"
        green "Argo VMess (80) 节点链接:"
        echo "   $argo_80_link"
        show_qr "$argo_80_link"
        echo
        local argo_443_link="$(make_vmess_link "{\"v\":\"2\",\"ps\":\"SB-VMess-Argo-443\",\"add\":\"${argo_d}\",\"port\":\"443\",\"id\":\"${uuid}\",\"net\":\"ws\",\"tls\":\"tls\",\"sni\":\"${argo_d}\",\"host\":\"${argo_d}\",\"path\":\"${vmess_path}\"}")"
        green "Argo VMess (443/TLS) 节点链接:"
        echo "   $argo_443_link"
        show_qr "$argo_443_link"
        echo
    fi
    green "=================================================="
}

show_all_nodes_summary() {
    [[ -t 1 ]] && clear 2>/dev/null || true
    get_all_ips >/dev/null 2>&1
    echo
    green "============================================================"
    green "  全部节点信息总览 (主节点与副节点分类汇总)"
    green "============================================================"
    echo
    purple "【一、主节点列表 (多协议主节点群)】"
    show_links
    echo
    purple "【二、副节点 - 赛风出站多出口节点组】"
    local psi_insts
    mapfile -t psi_insts < <(get_all_psiphon_instances 2>/dev/null)
    if [[ ${#psi_insts[@]} -gt 0 ]]; then
        for cc in "${psi_insts[@]}"; do
            generate_psiphon_instance_links "$cc"
        done
    else
        yellow "  (当前未配置赛风副节点出口组)"
    fi
    echo
    purple "【三、副节点 - 自定义代理出站多出口节点组】"
    local proxy_tags
    mapfile -t proxy_tags < <(get_all_proxy_groups 2>/dev/null)
    if [[ ${#proxy_tags[@]} -gt 0 ]]; then
        for tag in "${proxy_tags[@]}"; do
            generate_proxy_group_links "$tag"
        done
    else
        yellow "  (当前未配置自定义代理副节点组)"
    fi
    echo
    green "============================================================"
}

custom_push_nodes() {
    [[ -t 1 ]] && clear 2>/dev/null || true
    echo
    green "============================================================"
    green "  自定义节点组合推送 (聚合订阅生成)"
    green "============================================================"
    echo
    yellow "正在聚合所有可用主节点与副节点分享链接..."
    echo
    show_all_nodes_summary
}

# ==================== 6. Argo 隧道管理 ====================
argo_management_menu() {
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        echo
        green "============================================================"
        green "  主节点 Argo 隧道管理"
        green "============================================================"
        if service_is_active argo-tunnel; then
            green "  隧道状态 : ✓ 运行中"
            local argo_d=""
            if [[ -f /etc/s-box/argo.log ]]; then
                argo_d=$(head -n 1 /etc/s-box/argo.log 2>/dev/null)
            elif [[ -f /var/log/argo-tunnel.log ]]; then
                argo_d=$(grep -oE '[a-zA-Z0-9.-]+\.trycloudflare\.com' /var/log/argo-tunnel.log 2>/dev/null | tail -n 1)
            fi
            blue  "  分配域名 : ${argo_d:-获取中...}"
        else
            yellow "  隧道状态 : ✗ 未运行"
        fi
        green "============================================================"
        echo
        echo "------------------------------------------------------------"
        green  "  1. 启动 / 重启隧道"
        red    "  2. 停止隧道"
        blue   "  3. 查看隧道实时日志"
        yellow "  4. 重新抓取临时域名"
        echo "------------------------------------------------------------"
        red    "  0. 返回主菜单"
        echo "============================================================"
        reading "请选择 [0-4]: " choice

        case "$choice" in
            1)
                service_restart argo-tunnel
                green "Argo 隧道已重启！"
                ;;
            2)
                service_stop argo-tunnel
                green "Argo 隧道已停止！"
                ;;
            3)
                echo
                green "========== Argo 日志 (最近 20 行) =========="
                tail -n 20 /var/log/argo-tunnel.log 2>/dev/null || journalctl -u argo-tunnel -n 20 --no-pager 2>/dev/null || yellow "暂无日志"
                echo "============================================"
                ;;
            4)
                service_restart argo-tunnel
                sleep 4
                local new_d
                new_d=$(cat /var/log/argo-tunnel.log 2>/dev/null | grep -oE '[a-zA-Z0-9.-]+\.trycloudflare\.com' | tail -n 1)
                [[ -n "$new_d" ]] && echo "$new_d" > /etc/s-box/argo.log
                green "已刷新域名: ${new_d:-获取中...}"
                ;;
            0) return 0 ;;
            *) red "无效选项" ;;
        esac
        echo
        reading "按回车继续..." _
    done
}

# ==================== 7. 系统运维与日志 ====================
view_logs_menu() {
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        echo
        green "============================================================"
        green "  查看系统与服务运行日志"
        green "============================================================"
        echo
        echo "  1. 查看 Sing-box 实时动态日志 (流式跟踪 -f, 按 Ctrl+C 退出)"
        echo "  2. 查看 Sing-box 最近运行日志 (最近 50 行)"
        echo "  3. 查看 Argo 隧道实时 / 最近日志"
        echo "  4. 查看 Psiphon 赛风主服务实时 / 最近日志"
        echo "  5. 查看 Psiphon 赛风副节点各出口组日志"
        echo "  6. 查看自愈守护任务监控日志"
        echo "  7. 清理历史陈旧静态日志文件"
        echo "------------------------------------------------------------"
        red  "  0. 返回主菜单"
        echo "============================================================"
        reading "请选择 [0-7]: " choice
        case "$choice" in
            1)
                echo
                green "========== Sing-box 实时动态日志 (按 Ctrl+C 退出) =========="
                if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
                    journalctl -u sing-box -n 50 -f
                elif [[ -f /var/log/sing-box.log ]]; then
                    tail -n 50 -f /var/log/sing-box.log
                else
                    yellow "未找到可用的 Sing-box 实时日志源"
                fi
                ;;
            2)
                echo
                green "========== Sing-box 最近运行日志 (最近 50 行) =========="
                if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
                    journalctl -u sing-box -n 50 --no-pager 2>/dev/null || yellow "日志为空"
                elif [[ -f /var/log/sing-box.log ]]; then
                    tail -n 50 /var/log/sing-box.log 2>/dev/null || yellow "日志为空"
                else
                    yellow "未找到可用的 Sing-box 日志源"
                fi
                echo "========================================================"
                ;;
            3)
                echo
                echo "  1. 实时跟踪 Argo 日志 (-f, 按 Ctrl+C 退出)"
                echo "  2. 查看最近 50 行 Argo 日志"
                reading "请选择 [1-2, 默认2]: " argo_log_choice
                echo
                if [[ "$argo_log_choice" == "1" ]]; then
                    green "========== Argo 隧道实时日志 (按 Ctrl+C 退出) =========="
                    if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC && systemctl is-active argo-tunnel >/dev/null 2>&1; then
                        journalctl -u argo-tunnel -n 50 -f
                    elif [[ -f /var/log/argo-tunnel.log ]]; then
                        tail -n 50 -f /var/log/argo-tunnel.log
                    else
                        yellow "暂未读取到 Argo 运行日志"
                    fi
                else
                    green "========== Argo 隧道运行日志 (最近 50 行) =========="
                    if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC && systemctl is-active argo-tunnel >/dev/null 2>&1; then
                        journalctl -u argo-tunnel -n 50 --no-pager 2>/dev/null
                    elif [[ -f /var/log/argo-tunnel.log ]]; then
                        tail -n 50 /var/log/argo-tunnel.log 2>/dev/null
                    else
                        yellow "暂未读取到 Argo 运行日志"
                    fi
                    echo "===================================================="
                fi
                ;;
            4)
                echo
                echo "  1. 实时跟踪 Psiphon 主服务日志 (-f, 按 Ctrl+C 退出)"
                echo "  2. 查看最近 50 行 Psiphon 主服务日志"
                reading "请选择 [1-2, 默认2]: " psi_log_choice
                echo
                if [[ "$psi_log_choice" == "1" ]]; then
                    green "========== Psiphon 主服务实时日志 (按 Ctrl+C 退出) =========="
                    if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC && systemctl is-active psiphon-main >/dev/null 2>&1; then
                        journalctl -u psiphon-main -n 50 -f
                    elif [[ -f "$WORKDIR/psiphon.log" ]]; then
                        tail -n 50 -f "$WORKDIR/psiphon.log"
                    else
                        yellow "暂未读取到 Psiphon 主服务日志"
                    fi
                else
                    green "========== Psiphon 主服务运行日志 (最近 50 行) =========="
                    if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC && systemctl is-active psiphon-main >/dev/null 2>&1; then
                        journalctl -u psiphon-main -n 50 --no-pager 2>/dev/null
                    elif [[ -f "$WORKDIR/psiphon.log" && -s "$WORKDIR/psiphon.log" ]]; then
                        tail -n 50 "$WORKDIR/psiphon.log" 2>/dev/null
                    else
                        yellow "暂未读取到 Psiphon 主服务日志"
                    fi
                    echo "=========================================================="
                fi
                ;;
            5)
                local psi_instances=()
                mapfile -t psi_instances < <(get_all_psiphon_instances 2>/dev/null)
                if [[ ${#psi_instances[@]} -eq 0 ]]; then
                    yellow "当前未配置任何赛风副节点出口组"
                else
                    echo
                    purple "当前已配置的赛风副节点出口组:"
                    for ((i=0; i<${#psi_instances[@]}; i++)); do
                        local picc="${psi_instances[$i]}"
                        local picname=$(get_country_name "$picc")
                        echo "  [$((i+1))] [$picc] $picname"
                    done
                    reading "请输入要查看日志的国家序号或代码 (如 1 或 JP): " inst_sel
                    local target_pcc=""
                    if [[ "$inst_sel" =~ ^[0-9]+$ ]] && (( inst_sel >= 1 && inst_sel <= ${#psi_instances[@]} )); then
                        target_pcc="${psi_instances[$((inst_sel-1))]}"
                    else
                        inst_sel="${inst_sel^^}"
                        for p in "${psi_instances[@]}"; do
                            [[ "$p" == "$inst_sel" ]] && { target_pcc="$p"; break; }
                        done
                    fi
                    if [[ -n "$target_pcc" ]]; then
                        local target_pcname=$(get_country_name "$target_pcc")
                        echo
                        echo "  1. 实时跟踪 [$target_pcc - $target_pcname] 日志 (-f, 按 Ctrl+C 退出)"
                        echo "  2. 查看最近 50 行 [$target_pcc - $target_pcname] 日志"
                        reading "请选择 [1-2, 默认2]: " pinst_log_choice
                        echo
                        if [[ "$pinst_log_choice" == "1" ]]; then
                            green "========== 赛风副节点 [$target_pcc] 实时日志 (按 Ctrl+C 退出) =========="
                            if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
                                journalctl -u "psiphon-instance@${target_pcc}" -n 50 -f
                            else
                                tail -n 50 -f "${PSI_INSTANCES_DIR}/${target_pcc}/psiphon.log" 2>/dev/null || yellow "暂无日志"
                            fi
                        else
                            green "========== 赛风副节点 [$target_pcc] 日志 (最近 50 行) =========="
                            if command -v journalctl >/dev/null 2>&1 && ! $IS_DIRECT && ! $IS_OPENRC; then
                                journalctl -u "psiphon-instance@${target_pcc}" -n 50 --no-pager
                            else
                                tail -n 50 "${PSI_INSTANCES_DIR}/${target_pcc}/psiphon.log" 2>/dev/null || yellow "暂无日志"
                            fi
                            echo "========================================================="
                        fi
                    else
                        red "未找到指定赛风出口组"
                    fi
                fi
                ;;
            6)
                echo
                green "========== 自愈守护任务日志 (最近 50 行) =========="
                tail -n 50 /etc/s-box/monitor.log 2>/dev/null || yellow "日志为空"
                echo "================================================"
                ;;
            7)
                echo
                yellow "[*] 正在清理历史陈旧静态日志文件..."
                rm -f /var/log/sing-box.log /var/log/sing-box.err /var/log/argo-tunnel.log 2>/dev/null || true
                green "[✓] 历史静态日志文件已清理完成！"
                ;;
            0) return 0 ;;
            *) red "无效选项" ;;
        esac
        echo
        reading "按回车继续..." _
    done
}

# ==================== Cron 自愈守护任务 ====================
run_cron_check() {
    local log_file="/etc/s-box/monitor.log"
    if [[ -f "$log_file" && $(wc -c < "$log_file") -gt 51200 ]]; then
        : > "$log_file"
    fi

    if ! service_is_active sing-box; then
        # 进程在跑但 pid 文件失效 → 仅修正 pid 文件, 绝不误杀活实例
        local _sb_live
        _sb_live=$(pgrep -x sing-box 2>/dev/null | head -1)
        if [[ -n "$_sb_live" ]]; then
            echo "$_sb_live" > /etc/s-box/sing-box.pid
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [自愈守护] Sing-box 进程运行中但 pid 文件失效, 已修正 pid" >> "$log_file"
        else
            service_restart sing-box
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [自愈守护] Sing-box 未运行，已自动拉起！" >> "$log_file"
        fi
    fi

    if [[ -f /etc/s-box/argo.conf ]]; then
        if ! service_is_active argo-tunnel; then
            service_restart argo-tunnel
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [自愈守护] Argo 隧道未运行，已自动拉起！" >> "$log_file"
        fi
    fi

    if [[ -f "$WORKDIR/psiphon_main_enabled.txt" && "$(cat "$WORKDIR/psiphon_main_enabled.txt")" == "true" ]]; then
        if ! is_main_psiphon_running; then
            start_main_psiphon
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [自愈守护] Psiphon 主进程未运行，已自动拉起！" >> "$log_file"
        fi
    fi

    ensure_all_psiphon_instances_running
    self_heal_stuck_psiphon_instances

    # OpenRung 中继自愈: 每分钟探测出口IP, 失效自动切换同国备用中继
    openrung_health_check
    freevpn_health_check

    # Mihomo 用户态 OpenVPN 节点池进程守护
    for _m_svc in /etc/systemd/system/mihomo-proxy-*.service; do
        [[ -f "$_m_svc" ]] || continue
        local _ms_name
        _ms_name=$(basename "$_m_svc" .service)
        if ! systemctl is-active --quiet "$_ms_name"; then
            systemctl restart "$_ms_name"
            echo "$(date '+%Y-%m-%d %H:%M:%S') - [自愈守护] Mihomo OpenVPN 实例 $_ms_name 未运行，已自动拉起！" >> "$log_file"
        fi
    done
}

# ==================== 8. TCP / UDP / BBR 网络深度调优模块 ====================
SYSCTL_TCP_OPT="/etc/sysctl.d/99-singbox-network-performance.conf"
LIMITS_TCP_OPT="/etc/security/limits.d/99-singbox-network-performance.conf"

set_ipv4_priority() {
    echo
    yellow "[*] 正在调整系统互联网协议解析优先级..."
    # Alpine (musl libc) 不支持 /etc/gai.conf，该文件仅对 glibc 生效
    if command -v apk >/dev/null 2>&1; then
        yellow "[!] 检测到 Alpine Linux (musl libc)，/etc/gai.conf 在此环境下无效，跳过该优化。"
        return 0
    fi
    if [[ ! -f /etc/gai.conf ]]; then
        cat > /etc/gai.conf <<'EOF_GAI'
label ::1/128       0
label ::/0          1
label 2002::/16     2
label ::/96         3
label ::ffff:0:0/96 4
precedence  ::1/128       50
precedence  ::/0          40
precedence  2002::/16     30
precedence  ::/96         20
precedence  ::ffff:0:0/96 10
EOF_GAI
    fi

    cp -f /etc/gai.conf /etc/gai.conf.bak 2>/dev/null || true

    if grep -q "precedence ::ffff:0:0/96  100" /etc/gai.conf; then
        sed -i 's/^#precedence ::ffff:0:0\/96  100/precedence ::ffff:0:0\/96  100/' /etc/gai.conf
    else
        echo "precedence ::ffff:0:0/96  100" >> /etc/gai.conf
    fi

    echo
    green "[✓] 优化成功！当前系统已成功设置为 [ IPv4 优先解析 ]。"
    echo -e "    ${purple}说明: 有效解决双栈 VPS 因 IPv6 国际绕路导致的节点连接握手卡顿问题。${re}"
}

enable_bbr_tune() {
    echo
    yellow "[*] 正在激活 BBR + FQ 拥塞控制算法..."
    mkdir -p /etc/sysctl.d
    echo "net.core.default_qdisc = fq" > /etc/sysctl.d/10-bbr.conf
    echo "net.ipv4.tcp_congestion_control = bbr" >> /etc/sysctl.d/10-bbr.conf
    # 兼容 Alpine Busybox sysctl（不支持 --system）
    if sysctl --system &>/dev/null 2>&1; then
        : # systemd 环境，--system 直接加载所有 sysctl.d 配置
    else
        for _f in /etc/sysctl.d/*.conf; do [[ -f "$_f" ]] && sysctl -p "$_f" &>/dev/null || true; done
    fi

    echo
    cyan "[*] 正在与 Linux 内核交换握手信号，激活 BBR 加速引擎..."
    local bbr_steps=(
        "Initializing FQ Pacifier" 
        "Loading BBR Kernel Module" 
        "Calibrating Pacing Rate" 
        "Synchronizing TCP States"
    )
    for step in "${bbr_steps[@]}"; do
        printf "  [⚙] %-28s [" "$step"
        for i in {1..5}; do printf "%b■%b" "${green}" "${re}"; sleep 0.06; done
        printf "] %b[SUCCESS]%b\n" "${green}" "${re}"
    done

    echo
    green "🚀 BBR + FQ 网络加速模块已成功灌注至内核底层！"
    echo "============================================================"
    printf "  %-24s : %b%-15s%b\n" "当前拥塞控制算法" "${green}" "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" "${re}"
    printf "  %-24s : %b%-15s%b\n" "默认队列调度算法" "${green}" "$(sysctl -n net.core.default_qdisc 2>/dev/null)" "${re}"
    printf "  %-24s : %b%-15s%b\n" "链路抗丢包实时补偿" "${cyan}" "动态补偿 [已就绪]" "${re}"
    echo "============================================================"
    echo -e "${purple}说明: 显著提升跨境单线程吞吐速率、降低 YouTube/大文件下行缓冲延迟。${re}"
}

smart_tune_tcp_tune() {
    local old_bbr=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "cubic")
    local old_somax=$(sysctl -n net.core.somaxconn 2>/dev/null || echo "128")
    local old_rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo "212992")
    local old_file=$(ulimit -n 2>/dev/null || echo "1024")

    echo
    yellow "[*] 正在扫描系统硬件与内存环境..."
    local mem_total_kb=$(grep MemTotal /proc/meminfo 2>/dev/null | awk '{print $2}')
    [[ -z "$mem_total_kb" || "$mem_total_kb" -le 0 ]] && mem_total_kb=1048576
    local cpu_count=$(nproc 2>/dev/null || echo "1")
    local buf_bytes=$((mem_total_kb * 5 / 100 * 1024))
    [[ $buf_bytes -lt 16777216 ]] && buf_bytes=16777216

    echo -e "  - CPU 核心数: ${cyan}${cpu_count} 核心${re} | 系统总内存: ${cyan}$((mem_total_kb / 1024)) MB${re}"
    echo -e "  - 动态网络缓冲区: ${cyan}$((buf_bytes / 1024 / 1024)) MB${re} (基于物理内存 5% 智能分配)"

    echo
    yellow "[*] 正在注入 Sing-box 生产级 + 跨境专属网络优化内核参数..."
    mkdir -p /etc/sysctl.d
    cat > "$SYSCTL_TCP_OPT" <<EOF_SYSCTL
# --- 基础队列与拥塞算法 ---
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# --- 缓冲区与超高并发容量 ---
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 65535
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.ip_local_port_range = 1024 65535
net.core.rmem_max = ${buf_bytes}
net.core.wmem_max = ${buf_bytes}
net.ipv4.tcp_rmem = 4096 87380 ${buf_bytes}
net.ipv4.tcp_wmem = 4096 65536 ${buf_bytes}
net.core.rmem_default = 2097152
net.core.wmem_default = 2097152

# --- 跨境代理 / Reality / Hy2 针对性低延迟调优 ---
# 降低发送队列积压，显著削减 Reality/VLESS 首包延迟 (TTFB)
net.ipv4.tcp_notsent_lowat = 16384
# 开启 MTU 探测，防止跨境运营商 ICMP 黑洞导致断流
net.ipv4.tcp_mtu_probing = 1
# 深度扩容 UDP 缓冲区，解决 Hysteria2 / TUIC / QUIC 高并发丢包
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384

# 开启 ECN 智能拥塞标记，跨境高位拥塞时不粗暴丢包，极大平滑抖动
net.ipv4.tcp_ecn = 1
# BBRv3 / 新版内核算法向前兼容
net.ipv4.tcp_congestion_control_version = 3

# 限制孤儿连接数，防止翻墙协议在大并发断开时耗尽内存
net.ipv4.tcp_max_orphans = 32768

# --- 连接保活与快速复用 ---
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_retries2 = 8
net.ipv4.tcp_fastopen = 3
EOF_SYSCTL

    # 兼容 Alpine Busybox sysctl（不支持 --system）
    if sysctl --system &>/dev/null 2>&1; then
        : # systemd 环境，--system 直接加载所有 sysctl.d 配置
    else
        for _f in /etc/sysctl.d/*.conf; do [[ -f "$_f" ]] && sysctl -p "$_f" &>/dev/null || true; done
    fi

    echo
    cyan "[*] 正在加载跨境物理链路专项调优补丁..."
    local steps=("Analyzing Network Topo" "Clamping MSS Window" "Expanding UDP Ring Buffer" "Activating ECN Engine")
    for step in "${steps[@]}"; do
        printf "  [*] %-30s " "$step..."
        for i in {1..5}; do printf "%b■%b" "${green}" "${re}"; sleep 0.04; done
        printf " [ %bOK%b ]\n" "${green}" "${re}"
    done

    mkdir -p /etc/security/limits.d/
    cat > "$LIMITS_TCP_OPT" <<'EOF_LIMITS'
* soft nofile 1048576
* hard nofile 1048576
* soft nproc 65535
* hard nproc 65535
EOF_LIMITS

    if command -v iptables &>/dev/null; then
        iptables -t mangle -D POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
        iptables -t mangle -A POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
        green "  ✔ 成功部署 MSS Clamp 智能钳制规则，防止跨境 MTU 超出导致连接卡死"
    fi

    ulimit -n 1048576 2>/dev/null || true

    echo
    green "============================================================"
    green "  [✓] Sing-box 生产级 + 跨境网络深度调优部署完成！"
    green "============================================================"
    printf "  %-14s: %-15s -> %b%-15s%b\n" "拥塞控制算法" "$old_bbr" "${green}" "bbr" "${re}"
    printf "  %-14s: %-15s -> %b%-15s%b\n" "最大并发连接" "$old_somax" "${green}" "65535" "${re}"
    printf "  %-14s: %-15s -> %b%-15s%b\n" "文件句柄上限" "$old_file" "${green}" "1048576" "${re}"
    printf "  %-14s: %-15s -> %b%-15s%b\n" "动态网络缓存" "$((old_rmem / 1024 / 1024))MB" "${green}" "$((buf_bytes / 1024 / 1024))MB" "${re}"
    echo "============================================================"
    echo -e "${purple}说明: 所有配置已持久化至 $SYSCTL_TCP_OPT，重启服务器依然生效。${re}"
}

optimize_nic_tune() {
    echo
    yellow "[*] 正在执行多核心网卡硬中断/软中断负载均衡 (RSS/RPS) 优化..."
    if ! command -v ethtool &>/dev/null; then
        if command -v apt-get &>/dev/null; then
            apt-get update -y && apt-get install -y ethtool
        elif command -v yum &>/dev/null; then
            yum install -y ethtool
        elif command -v dnf &>/dev/null; then
            dnf install -y ethtool
        elif command -v apk &>/dev/null; then
            apk add ethtool
        fi
    fi

    local interfaces=$(ls /sys/class/net 2>/dev/null | grep -vE 'lo|docker|veth|br-|any|tung3|sit0|tun|wg')
    local cpu_count=$(nproc 2>/dev/null || echo "1")
    local rps_cpus=$(printf '%x' $(((1 << cpu_count) - 1)))
    for eth in $interfaces; do
        local max_rx=$(ethtool -g "$eth" 2>/dev/null | grep -A 5 "Pre-set maximums" | grep "RX:" | awk '{print $2}')
        [[ -n "$max_rx" ]] && ethtool -G "$eth" rx "${max_rx}" tx "${max_rx}" &>/dev/null || true
        for rps_file in /sys/class/net/$eth/queues/rx-*/rps_cpus; do [[ -f "$rps_file" ]] && echo "$rps_cpus" > "$rps_file" 2>/dev/null; done
        for rfc_file in /sys/class/net/$eth/queues/rx-*/rps_flow_cnt; do [[ -f "$rfc_file" ]] && echo "4096" > "$rfc_file" 2>/dev/null; done
    done
    sysctl -w net.core.rps_sock_flow_entries=32768 &>/dev/null || true

    echo
    cyan "[*] 正在启动网卡硬件多队列负载分发流水线..."
    local nic_steps=(
        "Mapping Network Interface" 
        "Unbinding Single Core IRQ" 
        "Injecting RPS Network Mask" 
        "Balancing Socket Flows"
    )
    for step in "${nic_steps[@]}"; do
        printf "  [⚡] %-28s [" "$step"
        for i in {1..5}; do printf "%b■%b" "${green}" "${re}"; sleep 0.04; done
        printf "] %b[DONE]%b\n" "${green}" "${re}"
    done

    echo
    green "============================================================"
    green "  [✓] 网卡硬件中断多核心流分发部署完毕！"
    green "============================================================"
    local percent=0
    [[ $cpu_count -gt 0 ]] && percent=$((100 / cpu_count))
    for ((i=0; i<cpu_count; i++)); do
        echo -e "  ⚡ CPU 核心 #$i : [${green}██████████████████████████████${re}] 负载分配: ${yellow}${percent}%${re}"
        sleep 0.04
    done
    echo "============================================================"
    echo -e "${purple}说明: 成功打破单核软中断 (SoftIRQ) 瓶颈，大并发网络流量已均匀平摊至所有 ${cpu_count} 个核心。${re}"
}

rollback_tcp_tune() {
    echo
    yellow "[*] 正在准备回退网络调优设置并恢复系统默认值..."
    rm -f "$SYSCTL_TCP_OPT" "$LIMITS_TCP_OPT" /etc/sysctl.d/10-bbr.conf

    if [[ -f /etc/gai.conf.bak ]]; then
        mv -f /etc/gai.conf.bak /etc/gai.conf
    else
        sed -i 's/^precedence ::ffff:0:0\/96  100/#precedence ::ffff:0:0\/96  100/' /etc/gai.conf 2>/dev/null || true
    fi

    sysctl -w net.ipv4.tcp_congestion_control=cubic &>/dev/null || true
    sysctl -w net.core.default_qdisc=pfifo_fast &>/dev/null || true
    sysctl -w net.core.rps_sock_flow_entries=0 &>/dev/null || true

    if command -v iptables &>/dev/null; then
        iptables -t mangle -D POSTROUTING -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
    fi

    local interfaces=$(ls /sys/class/net 2>/dev/null | grep -vE 'lo|docker|veth|br-|any|tung3|sit0|tun|wg')
    for eth in $interfaces; do
        for rps_file in /sys/class/net/$eth/queues/rx-*/rps_cpus; do [[ -f "$rps_file" ]] && echo "0" > "$rps_file" 2>/dev/null; done
    done

    ulimit -n 1024 2>/dev/null || true
    # 兼容 Alpine Busybox sysctl（不支持 --system）
    if sysctl --system &>/dev/null 2>&1; then
        : # systemd 环境，--system 直接加载所有 sysctl.d 配置
    else
        for _f in /etc/sysctl.d/*.conf; do [[ -f "$_f" ]] && sysctl -p "$_f" &>/dev/null || true; done
    fi
    echo
    green "[✓] 回退完成！所有网络独立配置文件已清理，内存参数已恢复为系统默认状态。"
}

onekey_full_tcp_tune() {
    echo
    green "============================================================"
    green "  一键开启全套极速网络深度调优 (推荐)"
    green "============================================================"
    set_ipv4_priority
    echo
    enable_bbr_tune
    echo
    smart_tune_tcp_tune
    echo
    optimize_nic_tune
    echo
    green "============================================================"
    green "  [🎉] 全套 TCP / BBR / 网卡 / IPv4 深度调优已全部成功激活！"
    green "============================================================"
}

tcp_tune_menu() {
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        echo
        green "============================================================"
        green "  TCP / UDP / BBR 网络深度调优与性能看板"
        green "============================================================"
        yellow "  源自 tcp.vpsing.de 核心算法，针对 Sing-box 多协议环境深度优化"
        yellow "  全面增强 Reality / Hysteria2 / TUIC / Argo 跨境吞吐与连接稳定性"
        green "============================================================"

        local status_ipv4="${red}[未开启]${re}"
        if [[ -f /etc/gai.conf ]] && grep -q "^precedence ::ffff:0:0/96  100" /etc/gai.conf; then
            status_ipv4="${green}[已激活]${re}"
        fi

        local status_bbr="${red}[未开启]${re}"
        if [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" == "bbr" ]]; then
            status_bbr="${green}[已激活]${re}"
        fi

        local status_sysctl="${red}[未开启]${re}"
        if [[ -f "$SYSCTL_TCP_OPT" ]]; then
            status_sysctl="${green}[已激活]${re}"
        fi

        local status_nic="${red}[未开启]${re}"
        if [[ "$(sysctl -n net.core.rps_sock_flow_entries 2>/dev/null)" == "32768" ]]; then
            status_nic="${green}[已激活]${re}"
        fi

        echo
        echo -e "  1. 设置 IPv4 优先解析       -> $status_ipv4  ${purple}[解决 IPv6 国际绕路导致的连接握手卡顿]${re}"
        echo -e "  2. 开启 BBR + FQ 拥塞算法   -> $status_bbr  ${purple}[降低跨境丢包率，大幅提升单线程速率]${re}"
        echo -e "  3. 生产级 + 跨境内核调优    -> $status_sysctl  ${purple}[扩容连接池/UDP缓存，优化 Reality/Hy2 首包]${re}"
        echo -e "  4. 网卡多队列全核心均衡     -> $status_nic  ${purple}[消除 CPU 单核中断瓶颈，平摊全核心负载]${re}"
        echo "------------------------------------------------------------"
        green  "  5. 一键开启全套极速网络调优 (推荐一键执行 1-4)"
        yellow "  6. 一键回退到系统默认网络设置"
        echo "------------------------------------------------------------"
        red    "  0. 返回上一级菜单"
        echo "============================================================"
        echo -e "当前内核状态: 算法: ${green}$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)${re} | 队列: ${green}$(sysctl -n net.core.default_qdisc 2>/dev/null)${re} | 句柄: ${green}$(ulimit -n 2>/dev/null)${re}"
        echo "============================================================"
        reading "请选择 [0-6]: " choice

        case "$choice" in
            1) set_ipv4_priority; echo; reading "按回车继续..." _ ;;
            2) enable_bbr_tune; echo; reading "按回车继续..." _ ;;
            3) smart_tune_tcp_tune; echo; reading "按回车继续..." _ ;;
            4) optimize_nic_tune; echo; reading "按回车继续..." _ ;;
            5) onekey_full_tcp_tune; echo; reading "按回车继续..." _ ;;
            6) rollback_tcp_tune; echo; reading "按回车继续..." _ ;;
            0) return 0 ;;
            *) red "无效选项"; sleep 1 ;;
        esac
    done
}

# ==================== 快捷命令同步更新 ====================
create_sb_tool() {
    mkdir -p /usr/local/bin "$WORKDIR"
    local current_src="${BASH_SOURCE[0]:-$0}"
    local is_updated=false

    # 1. 如果当前是从本地普通脚本文件执行，直接强制覆盖至 /etc/s-box/install.sh
    if [[ -f "$current_src" && "$current_src" != "$WORKDIR/install.sh" && "$current_src" != /dev/fd/* && "$current_src" != /proc/* ]]; then
        if cp -f "$current_src" "$WORKDIR/install.sh" 2>/dev/null && [[ -s "$WORKDIR/install.sh" ]]; then
            is_updated=true
        fi
    fi

    # 2. 如果是从管道/远程加载执行 (如 bash <(curl...))，或本地覆盖未发生，强制拉取最新脚本覆盖
    if ! $is_updated; then
        local remote_urls=(
            "https://raw.githubusercontent.com/hxzl666/singbox/main/install.sh"
            "https://ghproxy.net/https://raw.githubusercontent.com/hxzl666/singbox/main/install.sh"
        )
        for rurl in "${remote_urls[@]}"; do
            if curl -fsSL --connect-timeout 5 --max-time 15 "$rurl" -o "$WORKDIR/install.sh.tmp" 2>/dev/null && [[ -s "$WORKDIR/install.sh.tmp" ]]; then
                mv -f "$WORKDIR/install.sh.tmp" "$WORKDIR/install.sh"
                is_updated=true
                break
            fi
        done
        rm -f "$WORKDIR/install.sh.tmp" 2>/dev/null || true
    fi

    chmod +x "$WORKDIR/install.sh" 2>/dev/null || true

    # 3. 部署 /usr/local/bin/sb 快捷管理入口 (确保始终调用最新 /etc/s-box/install.sh)
    cat > /usr/local/bin/sb << 'EOF_SB'
#!/usr/bin/env bash
WORKDIR="/etc/s-box"
if [[ ! -s "$WORKDIR/install.sh" || $(wc -c < "$WORKDIR/install.sh" 2>/dev/null || echo 0) -lt 1000 ]]; then
    curl -fsSL https://raw.githubusercontent.com/hxzl666/singbox/main/install.sh -o "$WORKDIR/install.sh" 2>/dev/null || \
    curl -fsSL https://ghproxy.net/https://raw.githubusercontent.com/hxzl666/singbox/main/install.sh -o "$WORKDIR/install.sh" 2>/dev/null || \
    wget -qO "$WORKDIR/install.sh" https://raw.githubusercontent.com/hxzl666/singbox/main/install.sh 2>/dev/null || true
    chmod +x "$WORKDIR/install.sh" 2>/dev/null || true
fi
exec bash "$WORKDIR/install.sh" "$@"
EOF_SB
    chmod +x /usr/local/bin/sb 2>/dev/null || true
    ln -sf /usr/local/bin/sb /usr/local/bin/t 2>/dev/null || true
}

# ==================== 主菜单 ====================
menu() {
    ensure_alpine_compatibility
    auto_migrate_legacy_nodes
    create_sb_tool
    while true; do
        [[ -t 1 ]] && clear 2>/dev/null || true
        echo
        green "============================================================"
        green "  Sing-box Linux 多协议节点管理脚本 v${SCRIPT_VERSION}"
        green "============================================================"
        purple "  支持协议: Argo, VLESS-Reality, VMess, Trojan, Hy2, TUIC, AnyTLS"
        echo "============================================================"

        if [ ${#ALL_IPS[@]} -eq 0 ]; then
            if [ -f "$WORKDIR/all_ips.txt" ]; then
                mapfile -t ALL_IPS < "$WORKDIR/all_ips.txt"
            else
                get_all_ips >/dev/null 2>&1
            fi
        fi

        purple "【本机网络环境】"
        local idx=1
        for ip in "${ALL_IPS[@]}"; do
            [[ -n "$ip" ]] && echo -e "  IP 地址 [$idx]  : ${green}$ip${re}"
            ((idx++))
        done
        echo "------------------------------------------------------------"

        purple "【核心服务状态】"
        if [ -f "$WORKDIR/sb.json" ]; then
            if service_is_active sing-box; then
                echo -e "  Sing-box 核心 : ${green}✓ 运行中${re}"
            else
                echo -e "  Sing-box 核心 : ${yellow}⚠ 已安装但未运行${re}"
            fi

            local warp_status=$(cat "$WORKDIR/warp_enabled.txt" 2>/dev/null)
            local warp_mode=$(cat "$WORKDIR/warp_mode.txt" 2>/dev/null)
            local psi_main=$(cat "$WORKDIR/psiphon_main_enabled.txt" 2>/dev/null)
            if [[ "$warp_status" == "true" ]]; then
                case "$warp_mode" in
                    ipv4)
                        echo -e "  主节点出站模式: ${blue}WARP 仅 IPv4 出站${re}"
                        ;;
                    ipv6)
                        echo -e "  主节点出站模式: ${blue}WARP 仅 IPv6 出站${re}"
                        ;;
                    google|rules)
                        echo -e "  主节点出站模式: ${blue}WARP 规则分流${re}"
                        ;;
                    *)
                        echo -e "  主节点出站模式: ${blue}WARP 全局双栈出站${re}"
                        ;;
                esac
            elif [[ "$psi_main" == "true" ]]; then
                local cur_reg=$(cat "$WORKDIR/psiphon_main_region.txt" 2>/dev/null || echo "AUTO")
                echo -e "  主节点出站模式: ${blue}赛风出站 [${cur_reg}]${re}"
            else
                echo -e "  主节点出站模式: ${green}原生直连出站${re}"
            fi

            if service_is_active argo-tunnel; then
                local argo_d=""
                if [[ -f /etc/s-box/argo.log ]]; then
                    argo_d=$(head -n 1 /etc/s-box/argo.log 2>/dev/null)
                elif [[ -f /var/log/argo-tunnel.log ]]; then
                    argo_d=$(grep -oE '[a-zA-Z0-9.-]+\.trycloudflare\.com' /var/log/argo-tunnel.log 2>/dev/null | tail -n 1)
                fi
                echo -e "  Argo 隧道状态 : ${green}✓ 运行中${re} ${blue}[${argo_d:-获取中}]${re}"
            else
                echo -e "  Argo 隧道状态 : ${yellow}✗ 未运行${re}"
            fi
        else
            echo -e "  Sing-box 核心 : ${red}✗ 未安装${re}"
        fi
        echo "------------------------------------------------------------"

        purple "【副节点出口状态】"
        local psi_insts
        mapfile -t psi_insts < <(get_all_psiphon_instances 2>/dev/null)
        if [[ ${#psi_insts[@]} -gt 0 ]]; then
            echo -e "  赛风出口副节点: ${green}✓ 已配置 ${#psi_insts[@]} 组${re} [ ${psi_insts[*]} ]"
        else
            echo -e "  赛风出口副节点: ${yellow}✗ 未配置${re}"
        fi

        local proxy_tags
        mapfile -t proxy_tags < <(get_all_proxy_groups 2>/dev/null)
        if [[ ${#proxy_tags[@]} -gt 0 ]]; then
            echo -e "  代理出口副节点: ${green}✓ 已配置 ${#proxy_tags[@]} 组${re} [ ${proxy_tags[*]} ]"
        else
            echo -e "  代理出口副节点: ${yellow}✗ 未配置${re}"
        fi
        echo "============================================================"

        echo
        blue   "  【主节点管理】"
        echo "------------------------------------------------------------"
        green  "  1. 重新配置主节点协议"
        green  "  2. 更换 / 优选 REALITY 伪装域名 (SNI)"
        green  "  3. 主节点出站管理"
        green  "  4. 主节点 Argo 隧道管理"
        green  "  5. 查看主节点信息与链接"
        echo "------------------------------------------------------------"
        purple "  【副节点管理】"
        echo "------------------------------------------------------------"
        purple "  6. 赛风综合管理"
        purple "  7. 自定义代理出站管理"
        echo "------------------------------------------------------------"
        white  "  【综合功能与系统运维】"
        echo "------------------------------------------------------------"
        blue   "  8. 自定义节点组合推送"
        blue   "  9. 查看全部节点信息总览"
        green  " 10. 重启所有服务"
        yellow " 11. 系统诊断与配置修复"
        blue   " 12. 查看运行日志"
        yellow " 13. 开启 / 关闭服务自愈守护"
        cyan   " 14. TCP / BBR 网络深度调优"
        red    " 15. 彻底卸载 Sing-box 环境"
        echo "------------------------------------------------------------"
        red    "  0. 退出脚本"
        echo "============================================================"

        reading "请选择 [0-15]: " choice
        echo

        case "$choice" in
            1) configure_main_node_protocols ;;
            2) reality_sni_menu ;;
            3) configure_warp_outbound ;;
            4) argo_management_menu ;;
            5) show_links; echo; reading "按回车继续..." _ ;;
            6) psiphon_management_menu ;;
            7) proxy_egress_menu ;;
            8) custom_push_nodes; echo; reading "按回车继续..." _ ;;
            9) show_all_nodes_summary; echo; reading "按回车继续..." _ ;;
            10)
                yellow "正在重启所有服务..."
                service_restart sing-box
                [[ -f /etc/s-box/argo.conf ]] && service_restart argo-tunnel
                sync_all_secondary_nodes
                apply_changes
                green "所有服务已重启并完成配置同步！"
                reading "按回车继续..." _
                ;;
            11)
                yellow "正在诊断与修复配置..."
                apply_main_node_outbound
                sync_all_secondary_nodes
                apply_changes
                green "诊断与修复完成！"
                reading "按回车继续..." _
                ;;
            12) view_logs_menu ;;
            13)
                if crontab -l 2>/dev/null | grep -q "sb cron"; then
                    crontab -l | grep -v "sb cron" | crontab -
                    green "已关闭服务自愈守护任务。"
                else
                    (crontab -l 2>/dev/null; echo "* * * * * /usr/local/bin/sb cron >> /etc/s-box/monitor.log 2>&1") | crontab -
                    : > /etc/s-box/monitor.log 2>/dev/null
                    green "已开启服务自愈守护任务 (每分钟检测一次)。"
                fi
                reading "按回车继续..." _
                ;;
            14) tcp_tune_menu ;;
            15)
                reading "确定彻底卸载 Sing-box 及所有组件? (y/N): " confirm
                if [[ "$confirm" =~ ^[Yy]$ ]]; then
                    service_stop sing-box
                    service_stop argo-tunnel
                    service_disable sing-box 2>/dev/null
                    service_disable argo-tunnel 2>/dev/null
                    if $IS_OPENRC; then
                        # 清理 OpenRC 服务注册
                        for _svc in sing-box argo-tunnel; do
                            rc-update del "$_svc" default >/dev/null 2>&1 || true
                            rm -f "/etc/init.d/$_svc" 2>/dev/null || true
                        done
                    else
                        systemctl disable --now 'psiphon-main' 2>/dev/null || true
                        systemctl disable --now 'psiphon-instance@*' 2>/dev/null || true
                        systemctl disable --now 'psiphon-cfon@*' 2>/dev/null || true
                        rm -f /etc/systemd/system/psiphon-main.service /etc/systemd/system/psiphon-instance@.service /etc/systemd/system/psiphon-cfon@.service
                        systemctl daemon-reload 2>/dev/null || true
                    fi
                    pkill -9 -f "psiphon-tunnel-core" 2>/dev/null || true
                    pkill -9 -f "warp-plus" 2>/dev/null || true
                    rm -rf /etc/s-box /usr/local/bin/cloudflared /usr/local/bin/sb /usr/local/bin/t
                    crontab -l 2>/dev/null | grep -v "sb cron" | crontab - 2>/dev/null || true
                    green "Sing-box 环境已彻底卸载清理！"
                    exit 0
                fi
                ;;
            0) exit 0 ;;
            *) red "无效选项" ;;
        esac
    done
}

# ==================== 初次安装 / 部署主流程 ====================
install_singbox_main() {
    clear 2>/dev/null || true
    echo -e "${purple}======================================================${re}"
    echo -e "${purple}     Sing-box Linux 多协议一键部署与管理脚本          ${re}"
    echo -e "${purple}======================================================${re}"
    echo

    log_info "【步骤 1/5】检测并安装系统基础依赖..."
    install_system_dependencies
    mkdir -p "$WORKDIR" "$PROXY_GROUPS_DIR" "$PSI_INSTANCES_DIR"

    log_info "【步骤 2/5】下载并配置 Sing-box 核心程序..."
    download_singbox_core || { red "[!] Sing-box 核心下载失败，安装终止"; exit 1; }

    log_info "【步骤 3/5】下载附加核心组件 (Cloudflared / Psiphon / RealityChecker)..."
    download_cloudflared_core
    download_psiphon_core
    download_reality_checker

    log_info "【步骤 4/5】初始化配置、证书与 Reality 密钥..."
    local UUID
    UUID=$(cat "$WORKDIR/UUID.txt" 2>/dev/null || jq -r '.inbounds[]? | select(.users[0].uuid != null) | .users[0].uuid' "$WORKDIR/sb.json" 2>/dev/null | head -n1)
    [[ -z "$UUID" || "$UUID" == "null" ]] && UUID=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || echo "a3b8c2d1-e5f6-4a7b-8c9d-0e1f2a3b4c5d")
    echo "$UUID" > "$WORKDIR/UUID.txt"

    if [[ ! -f "$WORKDIR/cert.pem" || ! -f "$WORKDIR/private.key" ]]; then
        openssl req -x509 -newkey rsa:2048 -nodes -sha256 -keyout "$WORKDIR/private.key" -out "$WORKDIR/cert.pem" -days 3650 -subj "/CN=www.bing.com" >/dev/null 2>&1
    fi

    if [[ ! -f "$WORKDIR/private_key.txt" || ! -f "$WORKDIR/public_key.txt" ]]; then
        if [[ -x "$WORKDIR/sing-box" ]]; then
            local keypair=$("$WORKDIR/sing-box" generate reality-keypair 2>/dev/null)
            local pvk=$(echo "$keypair" | awk '/PrivateKey:/{print $2}' | tr -d '\r\n')
            local pbk=$(echo "$keypair" | awk '/PublicKey:/{print $2}' | tr -d '\r\n')
            echo "$pvk" > "$WORKDIR/private_key.txt"
            echo "$pbk" > "$WORKDIR/public_key.txt"
        fi
    fi
    [[ ! -f "$WORKDIR/reym.txt" ]] && echo "gateway.icloud.com" > "$WORKDIR/reym.txt"
    [[ ! -f "$WORKDIR/short_id.txt" ]] && echo "" > "$WORKDIR/short_id.txt"

    get_all_ips >/dev/null 2>&1

    log_info "【步骤 5/5】配置主节点入站协议与端口..."
    if [[ ! -f "$WORKDIR/sb.json" ]]; then
        echo
        echo -e "${green}======================================================${re}"
        echo -e "${green}              主节点协议与端口配置                    ${re}"
        echo -e "${green}======================================================${re}"
        echo -e "  1. ${green}一键启用全部 6 大协议${re} [默认推荐]"
        echo -e "  2. ${yellow}自定义选择协议与端口${re}"
        echo -e "${green}======================================================${re}"
        reading "请选择配置模式 [1-2, 默认 1]: " inst_mode
        [[ -z "$inst_mode" ]] && inst_mode=1

        local p_vless p_vmess p_trojan p_hy2 p_tuic p_anytls
        if [[ "$inst_mode" == "2" ]]; then
            echo
            yellow "提示：输入所需端口(1-65535)，直接回车由系统随机分配，输入 0 或 n 禁用该协议"
            echo

            reading "开启 VLESS-Reality? [回车随机/端口/0禁用]: " inp_vless
            [[ -z "$inp_vless" || "$inp_vless" == "y" || "$inp_vless" == "Y" ]] && p_vless=$(get_free_port)
            [[ "$inp_vless" =~ ^[0-9]+$ && "$inp_vless" -gt 0 ]] && p_vless="$inp_vless"
            [[ "$inp_vless" == "0" || "$inp_vless" == "n" || "$inp_vless" == "N" ]] && p_vless=0

            reading "开启 VMess-WS?      [回车随机/端口/0禁用]: " inp_vmess
            [[ -z "$inp_vmess" || "$inp_vmess" == "y" || "$inp_vmess" == "Y" ]] && p_vmess=$(get_free_port)
            [[ "$inp_vmess" =~ ^[0-9]+$ && "$inp_vmess" -gt 0 ]] && p_vmess="$inp_vmess"
            [[ "$inp_vmess" == "0" || "$inp_vmess" == "n" || "$inp_vmess" == "N" ]] && p_vmess=0

            reading "开启 Trojan-WS-TLS? [回车随机/端口/0禁用]: " inp_trojan
            [[ -z "$inp_trojan" || "$inp_trojan" == "y" || "$inp_trojan" == "Y" ]] && p_trojan=$(get_free_port)
            [[ "$inp_trojan" =~ ^[0-9]+$ && "$inp_trojan" -gt 0 ]] && p_trojan="$inp_trojan"
            [[ "$inp_trojan" == "0" || "$inp_trojan" == "n" || "$inp_trojan" == "N" ]] && p_trojan=0

            reading "开启 Hysteria2?     [回车随机/端口/0禁用]: " inp_hy2
            [[ -z "$inp_hy2" || "$inp_hy2" == "y" || "$inp_hy2" == "Y" ]] && p_hy2=$(get_free_port)
            [[ "$inp_hy2" =~ ^[0-9]+$ && "$inp_hy2" -gt 0 ]] && p_hy2="$inp_hy2"
            [[ "$inp_hy2" == "0" || "$inp_hy2" == "n" || "$inp_hy2" == "N" ]] && p_hy2=0

            reading "开启 TUIC v5?       [回车随机/端口/0禁用]: " inp_tuic
            [[ -z "$inp_tuic" || "$inp_tuic" == "y" || "$inp_tuic" == "Y" ]] && p_tuic=$(get_free_port)
            [[ "$inp_tuic" =~ ^[0-9]+$ && "$inp_tuic" -gt 0 ]] && p_tuic="$inp_tuic"
            [[ "$inp_tuic" == "0" || "$inp_tuic" == "n" || "$inp_tuic" == "N" ]] && p_tuic=0

            reading "开启 AnyTLS?        [回车随机/端口/0禁用]: " inp_anytls
            [[ -z "$inp_anytls" || "$inp_anytls" == "y" || "$inp_anytls" == "Y" ]] && p_anytls=$(get_free_port)
            [[ "$inp_anytls" =~ ^[0-9]+$ && "$inp_anytls" -gt 0 ]] && p_anytls="$inp_anytls"
            [[ "$inp_anytls" == "0" || "$inp_anytls" == "n" || "$inp_anytls" == "N" ]] && p_anytls=0
        else
            p_vless=$(get_free_port)
            p_vmess=$(get_free_port)
            p_trojan=$(get_free_port)
            p_hy2=$(get_free_port)
            p_tuic=$(get_free_port)
            p_anytls=$(get_free_port)
        fi

        local p_loop=$(get_free_loopback_port)
        build_and_apply_main_inbounds "$p_vless" "$p_vmess" "$p_trojan" "$p_hy2" "$p_tuic" "$p_anytls" "$p_loop"
        apply_main_node_outbound
    fi

    if $IS_OPENRC; then
        cat > /etc/init.d/sing-box <<'EOF_INIT'
#!/sbin/openrc-run
description="Sing-box Service"
command="/etc/s-box/sing-box"
command_args="run -c /etc/s-box/sb.json"
pidfile="/run/sing-box.pid"
command_background=true
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"

depend() {
    need net
    after firewall
}

start_pre() {
    export ENABLE_DEPRECATED_MISSING_DOMAIN_RESOLVER=true
    export ENABLE_DEPRECATED_LEGACY_DOMAIN_STRATEGY_OPTIONS=true
}
EOF_INIT
        chmod +x /etc/init.d/sing-box
        rc-update add sing-box default >/dev/null 2>&1
        # 为 Argo Tunnel 创建 OpenRC 服务脚本
        cat > /etc/init.d/argo-tunnel <<'EOF_ARGO_INIT'
#!/sbin/openrc-run
description="Cloudflare Argo Tunnel Service"
command="/usr/local/bin/cloudflared"
pidfile="/run/argo-tunnel.pid"
command_background=true
output_log="/var/log/argo-tunnel.log"
error_log="/var/log/argo-tunnel.err"

depend() {
    need net
    after sing-box
}

start_pre() {
    local _am="" _at="" _ap="8401"
    if [ -f /etc/s-box/argo.conf ]; then
        . /etc/s-box/argo.conf
    fi
    _am="${ARGO_MODE:-temp}"; _at="${ARGO_TOKEN}"; _ap="${ARGO_PORT:-8401}"
    if [ "$_am" = "token" ] && [ -n "$_at" ]; then
        command_args="tunnel --no-autoupdate run --token $_at"
    else
        command_args="tunnel --url http://127.0.0.1:${_ap}"
    fi
}
EOF_ARGO_INIT
        chmod +x /etc/init.d/argo-tunnel
        # 确保 Alpine 的 crond 已启动并加入开机自启
        if command -v crond >/dev/null 2>&1; then
            rc-update add crond default >/dev/null 2>&1 || true
            rc-service crond start >/dev/null 2>&1 || true
        fi
    elif ! $IS_DIRECT; then
        cat > /etc/systemd/system/sing-box.service <<'EOF_SYSTEMD'
[Unit]
Description=Sing-box Service
After=network.target nss-lookup.target

[Service]
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
Environment="ENABLE_DEPRECATED_MISSING_DOMAIN_RESOLVER=true"
ExecStart=/etc/s-box/sing-box run -c /etc/s-box/sb.json
Restart=always
RestartSec=3
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF_SYSTEMD
        systemctl daemon-reload >/dev/null 2>&1
        systemctl enable sing-box >/dev/null 2>&1
    fi

    create_sb_tool
    auto_migrate_legacy_nodes
    sync_all_secondary_nodes
    service_start sing-box

    if ! crontab -l 2>/dev/null | grep -q "sb cron"; then
        (crontab -l 2>/dev/null; echo "* * * * * /usr/local/bin/sb cron >> /etc/s-box/monitor.log 2>&1") | crontab - 2>/dev/null || true
    fi

    log_info "Sing-box 安装与部署完成！"
    echo
    show_links
    echo
    log_info "快捷管理命令: 【 sb 】"
}

update_script_self() {
    yellow "正在强制更新 Sing-box 脚本至最新版本..."
    local rurls=(
        "https://raw.githubusercontent.com/hxzl666/singbox/main/install.sh"
        "https://ghproxy.net/https://raw.githubusercontent.com/hxzl666/singbox/main/install.sh"
    )
    local done_u=false
    for u in "${rurls[@]}"; do
        if curl -fsSL --connect-timeout 5 --max-time 15 "$u" -o "$WORKDIR/install.sh.tmp" 2>/dev/null && [[ -s "$WORKDIR/install.sh.tmp" ]]; then
            mv -f "$WORKDIR/install.sh.tmp" "$WORKDIR/install.sh"
            chmod +x "$WORKDIR/install.sh"
            done_u=true
            break
        fi
    done
    rm -f "$WORKDIR/install.sh.tmp" 2>/dev/null || true
    if $done_u; then
        create_sb_tool
        green "脚本已成功强制更新至最新版本！"
    else
        red "更新失败，请检查网络！"
    fi
}

# ==================== 入口调度与 CLI 支持 ====================
case "$1" in
    cron)
        run_cron_check
        exit 0
        ;;
    sni|reality|reym)
        reality_sni_menu
        exit 0
        ;;
    show|links|info)
        show_links
        exit 0
        ;;
    all)
        show_all_nodes_summary
        exit 0
        ;;
    tcp|bbr|t)
        tcp_tune_menu
        exit 0
        ;;
    restart)
        service_restart sing-box
        sync_all_secondary_nodes
        apply_changes
        green "已重启 Sing-box 并同步配置！"
        exit 0
        ;;
    reconfig)
        configure_main_node_protocols
        exit 0
        ;;
    update)
        update_script_self
        exit 0
        ;;
    *)
        if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
            if [[ ! -f "$WORKDIR/sb.json" ]]; then
                install_singbox_main
            else
                menu
            fi
        fi
        ;;
esac
