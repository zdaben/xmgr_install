#!/bin/bash

# ==========================================
# Xray (VLESS + Reality) 极简稳定部署脚本
# ==========================================

# 终端配色定义
red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
cyan='\033[0;36m'
plain='\033[0m'

# 核心路径与常量定义
CONFIG_DIR="/usr/local/etc/xray"
CONFIG_FILE="${CONFIG_DIR}/config.json"
CACHE_FILE="${CONFIG_DIR}/.xray_info"
SCRIPT_PATH="/usr/local/bin/xmgr"
SYSCTL_FILE="/etc/sysctl.d/99-xray-bbr.conf"
CADDY_FILE="/etc/caddy/Caddyfile"
SITE_ROOT="/var/www/site"
SUB_DIR="/var/www/xmgr-sub"
SUB_TOKEN_FILE="${SUB_DIR}/.token"
XRAY_CADDY_DROPIN="/etc/systemd/system/xray.service.d/10-caddy-order.conf"
RESOLVED_DROPIN="/etc/systemd/resolved.conf.d/99-xmgr-dns.conf"
XRAY_INSTALL_URL="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
SITE_HTML_URL="https://raw.githubusercontent.com/zdaben/xmgr_install/main/index.html"

# 运行期状态变量
PKG_MGR=""
VALID_LOCAL_DOMAINS=()
LOCAL_WEB_PORT="443"
LOCAL_PROBE_IP="127.0.0.1"
ALREADY_MIGRATED=0
VPS_IPV4=""
VPS_IPV6=""
DOM_IP4=""
DOM_IP6=""
LAST_CHECK_MSG=""
SETUP_CADDY_DOMAIN=""
SETUP_CADDY_TARGET=""
SETUP_CADDY_TAKEOVER=0

# 检查是否为 Root 用户
[[ $EUID -ne 0 ]] && echo -e "${red}[错误] 必须使用 root 用户运行此脚本。${plain}" && exit 1

# 注册系统级全局命令（仅当以常规文件执行时复制自身）
if [ "$0" != "$SCRIPT_PATH" ]; then
    if [ -f "$0" ]; then
        cp -f "$0" "$SCRIPT_PATH"
        chmod 755 "$SCRIPT_PATH"
        if [ -z "${1:-}" ]; then
            echo -e "${green}[信息] 脚本已成功安装为全局系统命令: xmgr${plain}"
            echo -e "请运行 ${green}xmgr install${plain} 开始部署，或输入 ${green}xmgr help${plain} 查看可用命令。"
            exit 0
        fi
    else
        echo -e "${yellow}[提示] 检测到通过管道方式运行，请先下载为本地文件后执行：${plain}"
        echo -e "  curl -fsSL https://raw.githubusercontent.com/zdaben/xmgr_install/main/xmgr.sh -o ${SCRIPT_PATH} && chmod +x ${SCRIPT_PATH} && xmgr install"
        exit 1
    fi
fi

# ==========================================
# 基础环境与工具函数
# ==========================================

detect_pkg_mgr() {
    if command -v apt-get >/dev/null 2>&1; then
        PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
    else
        echo -e "${red}[错误] 未检测到受支持的包管理器 (apt/dnf/yum)。${plain}"
        exit 1
    fi
}

install_deps() {
    detect_pkg_mgr
    local pkgs_apt="curl wget tar unzip openssl iproute2 jq gnupg ca-certificates dnsutils"
    local pkgs_rpm="curl wget tar unzip openssl iproute jq ca-certificates bind-utils"
    local log_tmp
    log_tmp=$(mktemp)

    echo -e "状态: ${yellow}正在检查并安装系统基础依赖...${plain}"
    if [ "$PKG_MGR" = "apt" ]; then
        if ! apt-get update -y >"$log_tmp" 2>&1 || ! DEBIAN_FRONTEND=noninteractive apt-get install -y $pkgs_apt >>"$log_tmp" 2>&1; then
            echo -e "${red}[错误] 基础依赖安装失败，日志如下：${plain}"
            tail -n 20 "$log_tmp"
            rm -f "$log_tmp"
            exit 1
        fi
    else
        if ! "$PKG_MGR" install -y $pkgs_rpm >"$log_tmp" 2>&1; then
            echo -e "${red}[错误] 基础依赖安装失败，日志如下：${plain}"
            tail -n 20 "$log_tmp"
            rm -f "$log_tmp"
            exit 1
        fi
    fi
    rm -f "$log_tmp"
}

# 启用 BBR 拥塞控制（兼容现代 sysctl.d 规范）
enable_bbr() {
    if [ ! -f "$SYSCTL_FILE" ]; then
        cat > "$SYSCTL_FILE" <<EOF
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
        sysctl --system >/dev/null 2>&1 || sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || true
    fi
    local cur_cc
    cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    if [ "$cur_cc" != "bbr" ]; then
        echo -e "${yellow}[提示] BBR 拥塞控制未生效（当前: ${cur_cc}），可能受内核版本或虚拟化环境限制。${plain}"
    fi
}

# 安装或升级 Xray-core 官方内核
install_or_update_xray_core() {
    local action="${1:-install}"
    local log_tmp
    log_tmp=$(mktemp)

    echo -e "状态: ${yellow}正在部署最新版 Xray-core 官方内核...${plain}"
    if ! bash -c "$(curl -fsSL "$XRAY_INSTALL_URL")" @ "$action" >"$log_tmp" 2>&1; then
        echo -e "${red}[错误] Xray-core 部署失败，日志如下：${plain}"
        tail -n 25 "$log_tmp"
        rm -f "$log_tmp"
        exit 1
    fi
    rm -f "$log_tmp"

    if ! command -v xray >/dev/null 2>&1; then
        echo -e "${red}[错误] 未找到 xray 可执行文件，部署中止。${plain}"
        exit 1
    fi

    local ver
    ver=$(xray version 2>/dev/null | head -n 1)
    echo -e "当前内核: ${green}${ver}${plain}"
}

# UTF-8 安全的 URL 百分号编码
urlencode() {
    (
        export LC_ALL=C
        local string="$1"
        local length="${#string}"
        local i c
        for (( i = 0; i < length; i++ )); do
            c="${string:i:1}"
            case "$c" in
                [a-zA-Z0-9.~_-]) printf '%s' "$c" ;;
                *) printf '%%%02X' "'$c" ;;
            esac
        done
    )
}

get_loopback_ip() {
    if ip -4 addr show dev lo 2>/dev/null | grep -q "127.0.0.1"; then
        echo "127.0.0.1"
    else
        echo "::1"
    fi
}

format_host_port() {
    local host="$1"
    local port="$2"
    if [[ "$host" == *:* ]]; then
        echo "[${host}]:${port}"
    else
        echo "${host}:${port}"
    fi
}

detect_public_ips() {
    local url ip
    VPS_IPV4=""
    VPS_IPV6=""

    for url in "https://api.ipify.org" "https://ifconfig.me" "https://ip.sb"; do
        ip=$(curl -s4m5 "$url" 2>/dev/null | tr -d '[:space:]')
        if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            VPS_IPV4="$ip"
            break
        fi
    done

    if ip -6 addr show scope global 2>/dev/null | grep -q "inet6"; then
        for url in "https://api64.ipify.org" "https://ifconfig.me" "https://ip.sb"; do
            ip=$(curl -s6m5 "$url" 2>/dev/null | tr -d '[:space:]')
            if [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" == *:* ]]; then
                VPS_IPV6="$ip"
                break
            fi
        done
    fi
}

is_port_in_use() {
    local p="$1"
    ss -tln 2>/dev/null | grep -qE "(:${p}|\[::\]:${p})\s"
}

is_port_available_for_xray() {
    local p="$1"
    ! is_port_in_use "$p" || ss -tlnp 2>/dev/null | grep -E "(:${p}|\[::\]:${p})\s" | grep -q '"xray"'
}

random_high_port() {
    local p
    for _ in {1..30}; do
        p=$(shuf -i 10000-60000 -n 1)
        if ! is_port_in_use "$p"; then
            echo "$p"
            return 0
        fi
    done
    echo "24680"
}

resolve_domain_ips() {
    local domain="$1"
    DOM_IP4=$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1; exit}')
    DOM_IP6=$(getent ahostsv6 "$domain" 2>/dev/null | awk '{print $1}' | grep -v '^::ffff:' | head -n 1 || true)
}

is_domain_v4_only_for_vps() {
    local domain="$1"
    [ -z "$domain" ] || [ -z "$VPS_IPV4" ] && return 1
    resolve_domain_ips "$domain"
    [ "$DOM_IP4" = "$VPS_IPV4" ] && [ -z "$DOM_IP6" ]
}

is_domain_v6_only_for_vps() {
    local domain="$1"
    [ -z "$domain" ] || [ -z "$VPS_IPV6" ] && return 1
    resolve_domain_ips "$domain"
    [ "$DOM_IP6" = "$VPS_IPV6" ] && [ -z "$DOM_IP4" ]
}

# ==========================================
# 服务器 DNS 测速与低延迟优化模块
# ==========================================

is_systemd_resolved_stub() {
    command -v systemctl >/dev/null 2>&1 \
        && systemctl is-active --quiet systemd-resolved 2>/dev/null \
        && readlink -f /etc/resolv.conf 2>/dev/null | grep -q '/run/systemd/resolve/.*stub-resolv\.conf'
}

get_current_dns_servers() {
    local servers=""
    if is_systemd_resolved_stub; then
        if command -v resolvectl >/dev/null 2>&1; then
            servers=$(resolvectl dns 2>/dev/null \
                | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}|[0-9a-fA-F:]+:[0-9a-fA-F:]*' \
                | grep -vE '^(127\.0\.0\.5[34]|::1|fe80:)' \
                | awk '!seen[$0]++' || true)
        fi
        if [ -z "$servers" ] && [ -f /run/systemd/resolve/resolv.conf ]; then
            servers=$(awk '/^[[:space:]]*nameserver[[:space:]]+/ {print $2}' /run/systemd/resolve/resolv.conf 2>/dev/null \
                | grep -vE '^(127\.0\.0\.5[34]|::1|fe80:)' \
                | awk '!seen[$0]++' || true)
        fi
    fi

    if [ -z "$servers" ] && [ -f /etc/resolv.conf ]; then
        servers=$(awk '/^[[:space:]]*nameserver[[:space:]]+/ {print $2}' /etc/resolv.conf 2>/dev/null \
            | awk '!seen[$0]++' || true)
    fi

    [ -n "$servers" ] && printf '%s\n' "$servers"
}

is_private_dns_ip() {
    local ip="$1"
    [[ "$ip" =~ ^10\. ]] \
        || [[ "$ip" =~ ^192\.168\. ]] \
        || [[ "$ip" =~ ^169\.254\. ]] \
        || [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] \
        || [[ "$ip" =~ ^[fF][cCdD][0-9a-fA-F]{0,2}: ]] \
        || [[ "$ip" =~ ^[fF][eE]80: ]]
}

dns_provider_label() {
    case "$1" in
        1.1.1.1|1.0.0.1|2606:4700:4700::1111|2606:4700:4700::1001) echo "Cloudflare" ;;
        8.8.8.8|8.8.4.4|2001:4860:4860::8888|2001:4860:4860::8844) echo "Google" ;;
        9.9.9.10|149.112.112.10|2620:fe::10|2620:fe::fe:10)        echo "Quad9无过滤" ;;
        9.9.9.9|149.112.112.112|2620:fe::fe)                       echo "Quad9(带拦截)" ;;
        *)
            if is_private_dns_ip "$1"; then
                echo "内网 DNS"
            else
                echo "当前系统"
            fi
            ;;
    esac
}

probe_outbound_ms() {
    local family="$1"
    local url="https://www.google.com/generate_204"
    local raw code tcp_s tot_s
    raw=$(curl "$family" -o /dev/null -s -m 3 -w "%{http_code} %{time_connect} %{time_total}" "$url" 2>/dev/null || true)
    read -r code tcp_s tot_s <<< "$raw"
    if [[ "$code" =~ ^[23][0-9][0-9]$ ]] && [[ "$tot_s" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        awk -v c="$tcp_s" -v t="$tot_s" 'BEGIN { printf "%d %d", int(c*1000+0.5), int(t*1000+0.5) }'
        return 0
    fi
    return 1
}

measure_dns_ms() {
    local dns_ip="$1"
    local sum=0 count=0 dom out ms

    # 同时测试 Cloudflare 与非 Cloudflare 域名取均值，避免偏向单一厂商缓存
    for dom in "www.cloudflare.com" "github.com"; do
        out=$(dig +time=1 +tries=1 +noall +stats +answer @"$dns_ip" "$dom" A 2>/dev/null || true)
        if echo "$out" | grep -qE '[[:space:]]IN[[:space:]]+A[[:space:]]+'; then
            ms=$(echo "$out" | awk '/Query time:/ {print $4; exit}')
            if [[ "$ms" =~ ^[0-9]+$ ]]; then
                sum=$((sum + ms))
                count=$((count + 1))
            fi
        fi
    done

    if [ "$count" -eq 0 ]; then
        return 1
    fi
    echo $((sum / count))
    return 0
}

apply_system_dns() {
    local servers=()
    local s
    for s in "$@"; do
        [ -n "$s" ] && servers+=("$s")
    done
    if [ ${#servers[@]} -eq 0 ]; then
        echo -e "${red}[错误] 未提供有效 DNS 地址。${plain}"
        return 1
    fi
    local dns_line="${servers[*]}"
    local dns_desc="${servers[0]}"
    local idx
    for (( idx=1; idx<${#servers[@]}; idx++ )); do
        dns_desc+=" , ${servers[$idx]}"
    done
    local ts
    ts=$(date +%Y%m%d_%H%M%S)
    mkdir -p /var/backups

    local test_type="A"
    if ! ip -4 addr show scope global 2>/dev/null | grep -q "inet " && ip -6 addr show scope global 2>/dev/null | grep -q "inet6"; then
        test_type="AAAA"
    fi

    if is_systemd_resolved_stub; then
        local bak_dropin=""
        local had_dropin=0
        if [ -f "$RESOLVED_DROPIN" ]; then
            bak_dropin="/var/backups/xmgr_resolved_bak_${ts}"
            cp -f "$RESOLVED_DROPIN" "$bak_dropin"
            had_dropin=1
        fi
        mkdir -p "$(dirname "$RESOLVED_DROPIN")"
        cat > "$RESOLVED_DROPIN" <<EOF
[Resolve]
DNS=${dns_line}
FallbackDNS=1.1.1.1 8.8.8.8
Domains=~.
EOF
        systemctl restart systemd-resolved >/dev/null 2>&1 || true
        sleep 1

        if dig +time=2 +tries=1 +short example.com "$test_type" 2>/dev/null | grep -qE '^[0-9a-fA-F.:]+$'; then
            echo -e "${green}[成功] 已通过 systemd-resolved drop-in 切换 DNS 为: ${dns_desc}${plain}"
            echo -e "策略说明: ${cyan}已设置 Domains=~. 优先接管全局解析（覆盖 DHCP Per-Link DNS）${plain}"
            [ "$had_dropin" -eq 1 ] && echo -e "备份路径: ${cyan}${bak_dropin}${plain}"
            echo -e "配置文件: ${cyan}${RESOLVED_DROPIN}${plain}"
            return 0
        fi

        echo -e "${red}[错误] 新 DNS 解析校验失败，正在自动回滚...${plain}"
        if [ "$had_dropin" -eq 1 ]; then
            cp -f "$bak_dropin" "$RESOLVED_DROPIN"
        else
            rm -f "$RESOLVED_DROPIN"
        fi
        systemctl restart systemd-resolved >/dev/null 2>&1 || true
        return 1
    fi

    if [ -L /etc/resolv.conf ]; then
        local resolv_target
        resolv_target=$(readlink -f /etc/resolv.conf 2>/dev/null || echo "未知")
        echo -e "${yellow}[提示] 检测到 /etc/resolv.conf 为软链接 (-> ${resolv_target})，可能由 NetworkManager / resolvconf 托管，直接写入在续租或重启后可能被覆盖。${plain}"
    fi

    if command -v lsattr >/dev/null 2>&1 && [ -f /etc/resolv.conf ] && [ ! -L /etc/resolv.conf ]; then
        if lsattr /etc/resolv.conf 2>/dev/null | awk '{print $1}' | grep -q 'i'; then
            echo -e "${yellow}[提示] /etc/resolv.conf 已被锁定 (immutable)，跳过自动修改。${plain}"
            return 1
        fi
    fi

    local bak_resolv="/var/backups/resolv.conf.bak_${ts}"
    if [ -e /etc/resolv.conf ]; then
        cp -fL /etc/resolv.conf "$bak_resolv" 2>/dev/null || true
    fi

    local tmp_resolv
    tmp_resolv=$(mktemp)
    if [ -f /etc/resolv.conf ]; then
        grep -E '^[[:space:]]*(search|domain|options)[[:space:]]+' /etc/resolv.conf > "$tmp_resolv" 2>/dev/null || true
    fi
    for s in "${servers[@]}"; do
        echo "nameserver ${s}" >> "$tmp_resolv"
    done

    if ! cat "$tmp_resolv" > /etc/resolv.conf 2>/dev/null; then
        rm -f "$tmp_resolv"
        echo -e "${red}[错误] 写入 /etc/resolv.conf 失败，请检查文件权限。${plain}"
        return 1
    fi
    rm -f "$tmp_resolv"

    if dig +time=2 +tries=1 +short example.com "$test_type" 2>/dev/null | grep -qE '^[0-9a-fA-F.:]+$'; then
        echo -e "${green}[成功] 已切换系统 DNS 为: ${dns_desc}${plain}"
        echo -e "备份路径: ${cyan}${bak_resolv}${plain}"
        echo -e "${yellow}[提示] 如服务器重启后被 DHCP / cloud-init 覆盖，可自行调整 cloud-init/netplan 或手动执行 chattr +i /etc/resolv.conf。${plain}"
        return 0
    fi

    echo -e "${red}[错误] 新 DNS 解析校验失败，正在自动回滚...${plain}"
    [ -f "$bak_resolv" ] && cat "$bak_resolv" > /etc/resolv.conf 2>/dev/null || true
    return 1
}

check_and_optimize_dns() {
    local caller="${1:-standalone}"
    if ! command -v dig >/dev/null 2>&1; then
        if [ "$caller" = "standalone" ]; then
            install_deps
        else
            echo -e "${yellow}[提示] 未检测到 dig 命令，跳过 DNS 延迟检测。${plain}"
            return 0
        fi
    fi

    local has_v4=0 has_v6=0
    ip -4 addr show scope global 2>/dev/null | grep -q "inet " && has_v4=1
    ip -6 addr show scope global 2>/dev/null | grep -q "inet6" && has_v6=1
    [ "$has_v4" -eq 0 ] && [ "$has_v6" -eq 0 ] && has_v4=1

    local cur_raw=() cur_servers=()
    mapfile -t cur_raw < <(get_current_dns_servers)
    local _cd
    for _cd in "${cur_raw[@]}"; do
        [ -n "$_cd" ] && cur_servers+=("$_cd")
    done

    local primary_candidates=()
    local fallback_candidates=()
    if [ "$has_v4" -eq 1 ]; then
        primary_candidates+=("1.1.1.1" "1.0.0.1" "8.8.8.8" "8.8.4.4")
        fallback_candidates+=("9.9.9.10")
    fi
    if [ "$has_v6" -eq 1 ]; then
        primary_candidates+=("2606:4700:4700::1111" "2606:4700:4700::1001" "2001:4860:4860::8888" "2001:4860:4860::8844")
        fallback_candidates+=("2620:fe::10")
    fi

    [ "$caller" = "standalone" ] && echo ""
    echo -e "${cyan}正在检测当前系统 DNS 与 Cloudflare / Google DNS 的实际解析延迟...${plain}"

    local cur_primary="" cur_best_ms="" cur_dns ms has_private_dns=0
    declare -A measured_map=()
    for cur_dns in "${cur_servers[@]}"; do
        [ -z "$cur_dns" ] && continue
        is_private_dns_ip "$cur_dns" && has_private_dns=1
        [ -z "$cur_primary" ] && cur_primary="$cur_dns"
        if ms=$(measure_dns_ms "$cur_dns"); then
            measured_map["$cur_dns"]="$ms"
            echo -e "  当前 DNS: ${cur_dns} ($(dns_provider_label "$cur_dns")) -> ${green}${ms} ms${plain}"
            if [ -z "$cur_best_ms" ] || [ "$ms" -lt "$cur_best_ms" ]; then
                cur_best_ms="$ms"
                cur_primary="$cur_dns"
            fi
        else
            echo -e "  当前 DNS: ${cur_dns} ($(dns_provider_label "$cur_dns")) -> ${red}超时/不可用${plain}"
        fi
    done
    if [ ${#cur_servers[@]} -eq 0 ]; then
        echo -e "  当前 DNS: ${red}未检测到有效配置${plain}"
    fi

    local cand cand_label primary_ranked_lines="" primary_v4_lines="" primary_v6_lines="" cf_best_ms="" google_best_ms=""
    for cand in "${primary_candidates[@]}"; do
        if [ -n "${measured_map[$cand]+x}" ]; then
            ms="${measured_map[$cand]}"
        elif ms=$(measure_dns_ms "$cand"); then
            measured_map["$cand"]="$ms"
        else
            [ "$caller" = "standalone" ] && echo -e "  候选 DNS: ${cand} ($(dns_provider_label "$cand")) -> ${red}超时/不可用${plain}"
            continue
        fi
        cand_label=$(dns_provider_label "$cand")
        [ "$caller" = "standalone" ] && echo -e "  候选 DNS: ${cand} (${cand_label}) -> ${cyan}${ms} ms${plain}"
        primary_ranked_lines+="${ms} ${cand}"$'\n'
        if [[ "$cand" == *:* ]]; then
            primary_v6_lines+="${ms} ${cand}"$'\n'
        else
            primary_v4_lines+="${ms} ${cand}"$'\n'
        fi
        if [ "$cand_label" = "Cloudflare" ]; then
            if [ -z "$cf_best_ms" ] || [ "$ms" -lt "$cf_best_ms" ]; then
                cf_best_ms="$ms"
            fi
        elif [ "$cand_label" = "Google" ]; then
            if [ -z "$google_best_ms" ] || [ "$ms" -lt "$google_best_ms" ]; then
                google_best_ms="$ms"
            fi
        fi
    done

    local slow_threshold_ms=50
    local cf_slow=1 google_slow=1
    [ -n "$cf_best_ms" ] && [ "$cf_best_ms" -lt "$slow_threshold_ms" ] && cf_slow=0
    [ -n "$google_best_ms" ] && [ "$google_best_ms" -lt "$slow_threshold_ms" ] && google_slow=0

    local fallback_ranked_lines="" fallback_v4_lines="" fallback_v6_lines=""
    if [ "$cf_slow" -eq 1 ] && [ "$google_slow" -eq 1 ]; then
        [ "$caller" = "standalone" ] && echo -e "  ${yellow}[兜底] Cloudflare 与 Google 均不可用或延迟 ≥ ${slow_threshold_ms} ms，正在检测 Quad9 无过滤兜底 DNS...${plain}"
        for cand in "${fallback_candidates[@]}"; do
            if [ -n "${measured_map[$cand]+x}" ]; then
                ms="${measured_map[$cand]}"
            elif ms=$(measure_dns_ms "$cand"); then
                measured_map["$cand"]="$ms"
            else
                [ "$caller" = "standalone" ] && echo -e "  兜底 DNS: ${cand} ($(dns_provider_label "$cand")) -> ${red}超时/不可用${plain}"
                continue
            fi
            [ "$caller" = "standalone" ] && echo -e "  兜底 DNS: ${cand} ($(dns_provider_label "$cand")) -> ${cyan}${ms} ms${plain}"
            fallback_ranked_lines+="${ms} ${cand}"$'\n'
            if [[ "$cand" == *:* ]]; then
                fallback_v6_lines+="${ms} ${cand}"$'\n'
            else
                fallback_v4_lines+="${ms} ${cand}"$'\n'
            fi
        done
    elif [ "$caller" = "standalone" ]; then
        echo -e "  ${green}[说明] Cloudflare / Google 已有低延迟可用节点（< ${slow_threshold_ms} ms），未启用 Quad9 兜底。${plain}"
    fi

    if [ -z "$primary_ranked_lines" ] && [ -z "$fallback_ranked_lines" ]; then
        echo -e "${yellow}[提示] 所有候选公共 DNS（Cloudflare/Google/Quad9 无过滤）均不可达，保持现有 DNS 配置不变。${plain}"
        return 0
    fi

    local primary_best_list=() fallback_best_list=()
    if [ -n "$primary_ranked_lines" ]; then
        mapfile -t primary_best_list < <(printf '%s' "$primary_ranked_lines" | grep -v '^$' | sort -s -n -k1,1 | awk '!seen[$2]++')
    fi
    if [ -n "$fallback_ranked_lines" ]; then
        mapfile -t fallback_best_list < <(printf '%s' "$fallback_ranked_lines" | grep -v '^$' | sort -s -n -k1,1 | awk '!seen[$2]++')
    fi

    local use_quad9=0 p_ms p_ip q_ms q_ip
    if [ ${#primary_best_list[@]} -eq 0 ]; then
        use_quad9=1
    elif [ ${#fallback_best_list[@]} -gt 0 ]; then
        read -r p_ms p_ip <<< "${primary_best_list[0]}"
        read -r q_ms q_ip <<< "${fallback_best_list[0]}"
        if [ $((p_ms - q_ms)) -ge 15 ] || [ $((q_ms * 2)) -le "$p_ms" ]; then
            use_quad9=1
        fi
    fi

    local pool_v4_lines="$primary_v4_lines"
    local pool_v6_lines="$primary_v6_lines"
    if [ "$use_quad9" -eq 1 ]; then
        pool_v4_lines="${fallback_v4_lines}${primary_v4_lines}"
        pool_v6_lines="${fallback_v6_lines}${primary_v6_lines}"
    fi

    local rec_v4=() rec_v6=() best_v4_ms="" best_v6_ms="" _r_ms _r_ip _line
    if [ -n "$pool_v4_lines" ]; then
        while read -r _r_ms _r_ip; do
            [ -z "$_r_ip" ] && continue
            [ -z "$best_v4_ms" ] && best_v4_ms="$_r_ms"
            rec_v4+=("$_r_ip")
        done < <(printf '%s' "$pool_v4_lines" | grep -v '^$' | sort -s -n -k1,1 | awk '!seen[$2]++' | head -n 2)
    fi
    if [ -n "$pool_v6_lines" ]; then
        while read -r _r_ms _r_ip; do
            [ -z "$_r_ip" ] && continue
            [ -z "$best_v6_ms" ] && best_v6_ms="$_r_ms"
            rec_v6+=("$_r_ip")
        done < <(printf '%s' "$pool_v6_lines" | grep -v '^$' | sort -s -n -k1,1 | awk '!seen[$2]++' | head -n 2)
    fi

    # 按整体延迟最优的协议栈排在前面（双栈各取最快 2 条）
    local rec_servers=()
    local stack_order="v4_first"
    if [ ${#rec_v4[@]} -gt 0 ] && [ ${#rec_v6[@]} -gt 0 ]; then
        if [ "$best_v6_ms" -lt "$best_v4_ms" ]; then
            rec_servers=("${rec_v6[@]}" "${rec_v4[@]}")
            stack_order="v6_first"
        else
            rec_servers=("${rec_v4[@]}" "${rec_v6[@]}")
            stack_order="v4_first"
        fi
    elif [ ${#rec_v4[@]} -gt 0 ]; then
        rec_servers=("${rec_v4[@]}")
    else
        rec_servers=("${rec_v6[@]}")
        stack_order="v6_first"
    fi

    local best1="${rec_servers[0]}"
    local best1_ms="${measured_map[$best1]}"

    local is_already_optimal=0
    local cur_sig="" rec_sig=""
    [ ${#cur_servers[@]} -gt 0 ] && cur_sig="${cur_servers[*]}"
    [ ${#rec_servers[@]} -gt 0 ] && rec_sig="${rec_servers[*]}"
    if [ -n "$cur_sig" ] && [ "$cur_sig" = "$rec_sig" ]; then
        is_already_optimal=1
    fi

    local need_switch=0 reason="" quad9_note=""
    [ "$use_quad9" -eq 1 ] && quad9_note="（Cloudflare/Google 均不可用或延迟偏高，已触发 Quad9 无过滤兜底）"
    if [ "$is_already_optimal" -eq 0 ]; then
        if [ -z "$cur_best_ms" ]; then
            need_switch=1
            reason="当前系统 DNS 不可用或解析超时，建议切换至 ${best1} (${best1_ms} ms)${quad9_note}"
        elif [ "$best1" != "$cur_primary" ]; then
            if { [ "$cur_best_ms" -ge 30 ] && [ $((cur_best_ms - best1_ms)) -ge 15 ]; } \
                || { [ $((best1_ms * 2)) -le "$cur_best_ms" ] && [ $((cur_best_ms - best1_ms)) -ge 10 ]; }; then
                need_switch=1
                reason="当前 DNS (${cur_primary}: ${cur_best_ms} ms) 延迟偏高，检测到更低延迟 DNS ${best1} (${best1_ms} ms)${quad9_note}"
            fi
        fi
    fi

    local target_desc="" target_v4_desc="" target_v6_desc="" _ip _item
    for _ip in "${rec_servers[@]}"; do
        _item="${_ip} ($(dns_provider_label "$_ip"), ${measured_map[$_ip]} ms)"
        if [ -z "$target_desc" ]; then
            target_desc="$_item"
        else
            target_desc+=" / ${_item}"
        fi
    done
    for _ip in "${rec_v4[@]}"; do
        _item="${_ip} ($(dns_provider_label "$_ip"), ${measured_map[$_ip]} ms)"
        [ -z "$target_v4_desc" ] && target_v4_desc="$_item" || target_v4_desc+=" | ${_item}"
    done
    for _ip in "${rec_v6[@]}"; do
        _item="${_ip} ($(dns_provider_label "$_ip"), ${measured_map[$_ip]} ms)"
        [ -z "$target_v6_desc" ] && target_v6_desc="$_item" || target_v6_desc+=" | ${_item}"
    done

    if [ "$caller" = "standalone" ]; then
        echo ""
        local google_defaults=()
        [ "$has_v4" -eq 1 ] && google_defaults+=("8.8.8.8" "8.8.4.4")
        [ "$has_v6" -eq 1 ] && google_defaults+=("2001:4860:4860::8888" "2001:4860:4860::8844")
        local google_desc="${google_defaults[0]}"
        local g_idx
        for (( g_idx=1; g_idx<${#google_defaults[@]}; g_idx++ )); do
            google_desc+=" / ${google_defaults[$g_idx]}"
        done

        local cur_desc="未配置"
        if [ ${#cur_servers[@]} -gt 0 ]; then
            cur_desc="${cur_servers[*]}"
            [ -n "$cur_best_ms" ] && cur_desc+="（最快 ${cur_primary}: ${cur_best_ms} ms）"
        fi

        local dns_opt
        if [ "$is_already_optimal" -eq 1 ]; then
            echo -e "${green}[通过] 当前系统 DNS 已是最优组合，无需切换。${plain}"
            echo -e "  [${green}1${plain}] 保持当前 DNS（已是最优: ${cur_desc}）"
            echo -e "  [${green}2${plain}] 恢复默认 Google DNS (${google_desc})"
            read -p "请选择系统 DNS 操作 [默认: 1]: " dns_opt
            dns_opt=${dns_opt:-1}
            case "$dns_opt" in
                2)
                    apply_system_dns "${google_defaults[@]}" || true
                    ;;
                *)
                    echo -e "${green}[信息] 已保留现有 DNS 配置。${plain}"
                    ;;
            esac
        else
            if [ "$need_switch" -eq 1 ]; then
                echo -e "${yellow}[建议] ${reason}${plain}"
            else
                echo -e "${green}[通过] 当前 DNS (${cur_primary}: ${cur_best_ms} ms) 延迟良好；可按回车切换为最优组合。${plain}"
            fi
            if [ "$has_private_dns" -eq 1 ]; then
                echo -e "${red}[警告] 检测到当前使用云厂商/内网 DNS！切换为公共 DNS（含 systemd-resolved Domains=~.）可能导致内网域名或内网镜像源无法解析，请确认无需内网 DNS 后再切换。${plain}"
            fi
            echo -e "  [${green}1${plain}] 保持当前 DNS (${cur_desc})"
            echo -e "  [${green}2${plain}] 切换为最优推荐:"
            if [ "$stack_order" = "v6_first" ]; then
                [ -n "$target_v6_desc" ] && echo -e "      IPv6 优先: ${cyan}${target_v6_desc}${plain}"
                [ -n "$target_v4_desc" ] && echo -e "      IPv4 备选: ${cyan}${target_v4_desc}${plain}"
            else
                [ -n "$target_v4_desc" ] && echo -e "      IPv4 优先: ${cyan}${target_v4_desc}${plain}"
                [ -n "$target_v6_desc" ] && echo -e "      IPv6 备选: ${cyan}${target_v6_desc}${plain}"
            fi
            echo -e "  [${green}3${plain}] 恢复默认 Google DNS (${google_desc})"
            read -p "请选择系统 DNS 操作 [默认: 2]: " dns_opt
            dns_opt=${dns_opt:-2}
            case "$dns_opt" in
                2)
                    apply_system_dns "${rec_servers[@]}" || true
                    ;;
                3)
                    apply_system_dns "${google_defaults[@]}" || true
                    ;;
                *)
                    echo -e "${green}[信息] 已保留现有 DNS 配置。${plain}"
                    ;;
            esac
        fi
        check_and_optimize_outbound "dns" || true
    elif [ "$is_already_optimal" -eq 1 ]; then
        echo -e "${green}[通过] 当前系统 DNS 已是最优组合，无需切换。${plain}"
    elif [ "$need_switch" -eq 1 ]; then
        echo ""
        echo -e "${yellow}[建议] ${reason}${plain}"
        if [ "$has_private_dns" -eq 1 ]; then
            echo -e "${red}[警告] 检测到当前使用云厂商/内网 DNS！切换为公共 DNS（含 systemd-resolved Domains=~.）可能导致内网域名或内网镜像源无法解析，请确认无需内网 DNS 后再切换。${plain}"
        fi
        read -p "是否将系统 DNS 切换为 ${target_desc}？(y/N): " switch_dns
        if [[ "$switch_dns" =~ ^[Yy]$ ]]; then
            apply_system_dns "${rec_servers[@]}" || true
        else
            echo -e "${green}[信息] 已保留现有 DNS 配置。${plain}"
        fi
    else
        echo -e "${green}[通过] 当前 DNS (${cur_primary}: ${cur_best_ms} ms) 延迟良好，无需切换。${plain}"
    fi
}

update_xray_outbound_strategy() {
    local new_strategy="$1"
    if [ ! -f "$CONFIG_FILE" ]; then
        echo -e "${yellow}[提示] 未检测到 ${CONFIG_FILE}，跳过更新 Xray 出站策略。${plain}"
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1 || ! command -v xray >/dev/null 2>&1; then
        echo -e "${yellow}[提示] 缺少 jq 或 xray 命令，无法自动更新出站策略。${plain}"
        return 1
    fi

    local ts bak_cfg tmp_cfg
    ts=$(date +%Y%m%d_%H%M%S)
    bak_cfg="/var/backups/xray_config_bak_${ts}"
    tmp_cfg=$(mktemp)
    mkdir -p /var/backups
    cp -f "$CONFIG_FILE" "$bak_cfg"

    if ! jq --arg s "$new_strategy" '
        .outbounds |= map(
            if (.tag == "direct" or .protocol == "freedom") then
                if $s == "AsIs" then
                    (if .streamSettings.sockopt then
                        .streamSettings.sockopt |= del(.domainStrategy)
                        | (if (.streamSettings.sockopt | length) == 0 then .streamSettings |= del(.sockopt) else . end)
                        | (if (.streamSettings | length) == 0 then del(.streamSettings) else . end)
                    else . end)
                else
                    .streamSettings.sockopt.domainStrategy = $s
                end
            else . end
        )
    ' "$CONFIG_FILE" > "$tmp_cfg"; then
        rm -f "$tmp_cfg"
        echo -e "${red}[错误] 生成新 Xray 配置失败，已保持原配置不变。${plain}"
        return 1
    fi

    if ! xray run -test -c "$tmp_cfg" >/dev/null 2>&1; then
        rm -f "$tmp_cfg"
        echo -e "${red}[错误] 新出站策略配置校验未通过，已保持原配置不变。${plain}"
        return 1
    fi

    mv -f "$tmp_cfg" "$CONFIG_FILE"
    chmod 644 "$CONFIG_FILE"

    if ! systemctl restart xray >/dev/null 2>&1 || ! systemctl is-active --quiet xray 2>/dev/null; then
        echo -e "${red}[错误] 更新出站策略后 Xray 启动失败，正在自动回滚...${plain}"
        cp -f "$bak_cfg" "$CONFIG_FILE"
        chmod 644 "$CONFIG_FILE"
        systemctl restart xray >/dev/null 2>&1 || true
        return 1
    fi

    if [ -f "$CACHE_FILE" ]; then
        if grep -q '^XRAY_OUT_STRATEGY=' "$CACHE_FILE"; then
            sed -i -E "s|^XRAY_OUT_STRATEGY=.*|XRAY_OUT_STRATEGY=$(printf '%q' "$new_strategy")|" "$CACHE_FILE"
        else
            printf 'XRAY_OUT_STRATEGY=%q\n' "$new_strategy" >> "$CACHE_FILE"
        fi
        chmod 600 "$CACHE_FILE"
    fi

    echo -e "${green}[成功] 已更新 Xray 出站策略为: ${new_strategy}（备份: ${bak_cfg}）${plain}"
    return 0
}

check_and_optimize_outbound() {
    local caller="${1:-install}"
    local cur_strategy="${2:-AsIs}"
    OUT_STRATEGY="AsIs"

    local has_v4=0 has_v6=0
    if [ -n "$VPS_IPV4" ] && [ -n "$VPS_IPV6" ]; then
        has_v4=1; has_v6=1
    else
        ip -4 addr show scope global 2>/dev/null | grep -q "inet " && has_v4=1
        ip -6 addr show scope global 2>/dev/null | grep -q "inet6" && has_v6=1
    fi

    if [ "$has_v4" -eq 0 ] || [ "$has_v6" -eq 0 ]; then
        [ "$caller" = "dns" ] && echo -e "\n${cyan}出站检测: 当前为单栈网络，无需调整 Xray 出站 IP 优先级。${plain}"
        return 0
    fi

    if [ "$caller" = "dns" ] && [ -f "$CONFIG_FILE" ] && command -v jq >/dev/null 2>&1; then
        cur_strategy=$(jq -r '(.outbounds[] | select(.tag=="direct" or .protocol=="freedom") | .streamSettings.sockopt.domainStrategy) // "AsIs"' "$CONFIG_FILE" 2>/dev/null | head -n 1 || echo "AsIs")
        [ -z "$cur_strategy" ] && cur_strategy="AsIs"
    fi

    echo ""
    echo -e "${cyan}正在检测服务端出站到 Google 的 IPv4 / IPv6 延迟...${plain}"
    if [ "$caller" = "dns" ]; then
        echo -e "  说明: 出站策略仅影响经 Xray 代理转发的流量，不影响主力机现有网站与系统自身网络。"
        [ -f "$CONFIG_FILE" ] && echo -e "  当前 Xray 出站策略: ${green}${cur_strategy}${plain}"
    fi

    local v4_probe="" v6_probe="" v4_tcp="" v4_tot="" v6_tcp="" v6_tot=""
    if v4_probe=$(probe_outbound_ms -4); then
        read -r v4_tcp v4_tot <<< "$v4_probe"
        echo -e "  IPv4 出站 (Google): TCP ${v4_tcp} ms | 总耗时 ${v4_tot} ms"
    else
        echo -e "  IPv4 出站 (Google): ${red}超时/不可用${plain}"
    fi
    if v6_probe=$(probe_outbound_ms -6); then
        read -r v6_tcp v6_tot <<< "$v6_probe"
        echo -e "  IPv6 出站 (Google): TCP ${v6_tcp} ms | 总耗时 ${v6_tot} ms"
    else
        echo -e "  IPv6 出站 (Google): ${red}超时/不可用${plain}"
    fi

    local def_out_opt="1"
    local rec_strategy="AsIs"
    if [ "$cur_strategy" = "UseIPv6v4" ]; then
        def_out_opt="2"; rec_strategy="UseIPv6v4"
    elif [ "$cur_strategy" = "UseIPv4v6" ]; then
        def_out_opt="3"; rec_strategy="UseIPv4v6"
    fi

    if [ -n "$v6_tcp" ] && [ -z "$v4_tcp" ]; then
        def_out_opt="2"; rec_strategy="UseIPv6v4"
        echo -e "  ${green}建议: IPv4 不可用，优先使用 IPv6 (UseIPv6v4)${plain}"
    elif [ -n "$v4_tcp" ] && [ -z "$v6_tcp" ]; then
        def_out_opt="3"; rec_strategy="UseIPv4v6"
        echo -e "  ${green}建议: IPv6 不可用，优先使用 IPv4 (UseIPv4v6)${plain}"
    elif [ -n "$v4_tcp" ] && [ -n "$v6_tcp" ]; then
        if [ $((v6_tcp + 30)) -le "$v4_tcp" ] || [ $((v6_tot * 2)) -le "$v4_tot" ]; then
            def_out_opt="2"; rec_strategy="UseIPv6v4"
            echo -e "  ${green}建议: IPv6 到 Google 明显更快，推荐 UseIPv6v4（仅 IPv4 站点仍自动回退）${plain}"
        elif [ $((v4_tcp + 30)) -le "$v6_tcp" ] || [ $((v4_tot * 2)) -le "$v6_tot" ]; then
            def_out_opt="3"; rec_strategy="UseIPv4v6"
            echo -e "  ${green}建议: IPv4 到 Google 明显更快，推荐 UseIPv4v6${plain}"
        fi
    fi

    if [ "$caller" = "dns" ] && [ ! -f "$CONFIG_FILE" ]; then
        echo -e "  ${yellow}[提示] 当前尚未部署 Xray，仅展示出站测速结果。${plain}"
        return 0
    fi

    echo -e "  [${green}1${plain}] 系统默认 (AsIs)"
    echo -e "  [${green}2${plain}] 优先 IPv6，自动回退 IPv4 (UseIPv6v4)"
    echo -e "  [${green}3${plain}] 优先 IPv4，自动回退 IPv6 (UseIPv4v6)"
    local out_opt
    read -p "  请选择服务端出站 IP 策略 [默认: ${def_out_opt}]: " out_opt
    out_opt=${out_opt:-$def_out_opt}
    case "$out_opt" in
        2) OUT_STRATEGY="UseIPv6v4" ;;
        3) OUT_STRATEGY="UseIPv4v6" ;;
        *) OUT_STRATEGY="AsIs" ;;
    esac

    if [ "$caller" = "dns" ]; then
        if [ "$OUT_STRATEGY" = "$cur_strategy" ]; then
            echo -e "${green}[信息] 已保留当前 Xray 出站策略 (${cur_strategy})。${plain}"
        else
            update_xray_outbound_strategy "$OUT_STRATEGY" || true
        fi
        return 0
    fi
    echo -e "  已选出站策略: ${green}${OUT_STRATEGY}${plain}"
}

# ==========================================
# Reality 目标站点合规性校验
# ==========================================

check_reality_sni() {
    local domain="$1"
    local target_ip="${2:-}"
    local target_port="${3:-443}"
    LAST_CHECK_MSG=""

    # 本机站点直接用 openssl 验证（规避 xray tls ping 先发无 SNI 探测导致本机 Caddy 超时误判）
    if [ -n "$target_ip" ]; then
        local connect_addr s_out
        connect_addr=$(format_host_port "$target_ip" "$target_port")
        s_out=$(echo | timeout 4 openssl s_client -connect "$connect_addr" -servername "$domain" -tls1_3 -curves X25519 -alpn h2 2>&1 | tr -d '\0' || true)
        if ! echo "$s_out" | grep -qE "New, TLSv1\.3|Protocol[[:space:]]*:[[:space:]]*TLSv1\.3"; then
            LAST_CHECK_MSG="TLS 握手失败或不支持 TLS 1.3 + X25519"
            return 1
        fi
        if echo "$s_out" | grep -q "ALPN protocol: h2"; then
            LAST_CHECK_MSG="TLS1.3+H2+X25519"
        else
            LAST_CHECK_MSG="TLS1.3+X25519 (建议开启 HTTP/2)"
        fi
        return 0
    fi

    local ping_out=""
    local sni_block=""
    ping_out=$(timeout 8 xray tls ping "${domain}:${target_port}" 2>&1)

    sni_block=$(echo "$ping_out" | awk '/Pinging with SNI/{flag=1} flag')
    if [ -z "$sni_block" ] || ! echo "$sni_block" | grep -q "Handshake succeeded"; then
        LAST_CHECK_MSG="TLS 握手失败或连接超时"
        return 1
    fi

    if ! echo "$sni_block" | grep -qE "TLS Version:[[:space:]]*TLS 1\.3"; then
        LAST_CHECK_MSG="不支持 TLS 1.3"
        return 1
    fi

    if echo "$sni_block" | grep -qiE "CurveP256|CurveP384|CurveP521|RSA Exchange"; then
        LAST_CHECK_MSG="密钥交换非 X25519 (可能触发 HelloRetryRequest)"
        return 1
    fi

    local allowed_domains
    allowed_domains=$(echo "$sni_block" | awk -F':[[:space:]]+' '/Cert'\''s allowed domains:/ {print $2}' | tr -d '[]' | tail -n 1)
    if [ -n "$allowed_domains" ]; then
        local match_ok=0
        local ad suffix
        for ad in $allowed_domains; do
            if [ "$ad" = "$domain" ]; then
                match_ok=1
                break
            elif [[ "$ad" == \*.* ]]; then
                suffix="${ad#\*.}"
                if [[ "$domain" == *."$suffix" && "${domain%.$suffix}" != *.* ]]; then
                    match_ok=1
                    break
                fi
            fi
        done
        if [ $match_ok -eq 0 ]; then
            LAST_CHECK_MSG="证书域名与 SNI 不匹配 (${allowed_domains})"
            return 1
        fi
    fi

    local alpn_out
    alpn_out=$(echo | timeout 4 openssl s_client -connect "${domain}:${target_port}" -servername "$domain" -alpn h2 2>/dev/null || true)
    if ! echo "$alpn_out" | grep -q "ALPN protocol: h2"; then
        LAST_CHECK_MSG="TLS1.3+X25519 (建议开启 HTTP/2)"
        return 0
    fi

    local pq_tag="X25519"
    echo "$sni_block" | grep -qi "X25519MLKEM768" && pq_tag="X25519MLKEM768"
    LAST_CHECK_MSG="TLS1.3+H2+${pq_tag}"
    return 0
}

# ==========================================
# 系统防火墙管理（ufw / firewalld / iptables 互斥管理）
# ==========================================

remove_port_firewall() {
    local old_port="$1"
    [ -z "$old_port" ] && return 0

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw delete allow "${old_port}/tcp" >/dev/null 2>&1 || true
        return 0
    fi

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        firewall-cmd --permanent --remove-port="${old_port}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        return 0
    fi

    if command -v iptables >/dev/null 2>&1; then
        while iptables -C INPUT -p tcp --dport "$old_port" -j ACCEPT >/dev/null 2>&1; do
            iptables -D INPUT -p tcp --dport "$old_port" -j ACCEPT >/dev/null 2>&1 || break
        done
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        while ip6tables -C INPUT -p tcp --dport "$old_port" -j ACCEPT >/dev/null 2>&1; do
            ip6tables -D INPUT -p tcp --dport "$old_port" -j ACCEPT >/dev/null 2>&1 || break
        done
    fi
    command -v netfilter-persistent >/dev/null 2>&1 && netfilter-persistent save >/dev/null 2>&1 || true
}

apply_port_firewall() {
    local port="$1"
    local old_port="${2:-}"

    if [ -n "$old_port" ] && [ "$old_port" != "$port" ]; then
        remove_port_firewall "$old_port"
    fi

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${port}/tcp" >/dev/null 2>&1 || true
        return 0
    fi

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        return 0
    fi

    if command -v iptables >/dev/null 2>&1; then
        iptables -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || \
            iptables -I INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
    fi
    if command -v ip6tables >/dev/null 2>&1 && [ -n "$VPS_IPV6" ]; then
        ip6tables -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || \
            ip6tables -I INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
    fi
    if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null 2>&1 || true
    elif command -v iptables >/dev/null 2>&1; then
        echo -e "${yellow}[提示] 未检测到 netfilter-persistent，当前 iptables 放行规则在服务器重启后可能丢失。${plain}"
    fi
}

# ==========================================
# 自动建站模块（Caddy + GitHub 网页拉取 + 自动 HTTPS）
# ==========================================

ensure_caddy_enabled() {
    if ! command -v systemctl >/dev/null 2>&1; then
        echo -e "${yellow}[警告] 当前系统未检测到 systemctl，无法自动配置 Caddy 开机自启。${plain}"
        return 1
    fi

    if ! systemctl cat caddy >/dev/null 2>&1 && ! systemctl list-unit-files caddy.service 2>/dev/null | grep -q '^caddy\.service'; then
        echo -e "${red}[警告] 未检测到 caddy.service 系统服务单元，预装的 Caddy 可能无法开机自启，请检查安装方式。${plain}"
        return 1
    fi

    local state
    state=$(systemctl is-enabled caddy 2>/dev/null || true)
    if [[ "$state" == "masked" || "$state" == "masked-runtime" ]]; then
        echo -e "状态: ${yellow}检测到 Caddy 服务被屏蔽 (${state})，正在解除屏蔽...${plain}"
        if ! systemctl unmask caddy >/dev/null 2>&1; then
            echo -e "${red}[警告] 解除 Caddy 屏蔽失败，请手动执行: systemctl unmask caddy && systemctl enable caddy${plain}"
            return 1
        fi
        state=$(systemctl is-enabled caddy 2>/dev/null || true)
    fi

    if [ "$state" != "enabled" ]; then
        echo -e "状态: ${yellow}正在为 Caddy 开启开机自启...${plain}"
        if ! systemctl enable caddy >/dev/null 2>&1; then
            echo -e "${red}[警告] Caddy 开机自启设置失败，请手动执行: systemctl enable caddy${plain}"
            return 1
        fi
    fi

    state=$(systemctl is-enabled caddy 2>/dev/null || true)
    if [ "$state" = "enabled" ]; then
        return 0
    fi

    echo -e "${red}[警告] Caddy 开机自启校验未通过 (当前状态: ${state:-unknown})，服务器重启后可能导致 Reality 断连！${plain}"
    return 1
}

configure_xray_caddy_ordering() {
    local enable="${1:-0}"
    command -v systemctl >/dev/null 2>&1 || return 0

    if [ "$enable" = "1" ]; then
        mkdir -p "$(dirname "$XRAY_CADDY_DROPIN")"
        cat > "$XRAY_CADDY_DROPIN" <<'EOF'
[Unit]
Wants=caddy.service
After=network-online.target caddy.service
EOF
        systemctl daemon-reload >/dev/null 2>&1 || true
    else
        if [ -f "$XRAY_CADDY_DROPIN" ]; then
            rm -f "$XRAY_CADDY_DROPIN"
            rmdir "$(dirname "$XRAY_CADDY_DROPIN")" >/dev/null 2>&1 || true
            systemctl daemon-reload >/dev/null 2>&1 || true
        fi
    fi
}

install_caddy_pkg() {
    if command -v caddy >/dev/null 2>&1; then
        ensure_caddy_enabled || echo -e "${yellow}[警告] 已检测到预装 Caddy，但开机自启未能自动确认，请留意后续检查。${plain}"
        return 0
    fi

    local log_tmp key_tmp list_tmp
    log_tmp=$(mktemp)
    key_tmp=$(mktemp)
    list_tmp=$(mktemp)
    echo -e "状态: ${yellow}正在从 Caddy 官方源安装 Web 服务...${plain}"

    if [ "$PKG_MGR" = "apt" ]; then
        if ! DEBIAN_FRONTEND=noninteractive apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl gnupg >"$log_tmp" 2>&1; then
            tail -n 15 "$log_tmp" && rm -f "$log_tmp" "$key_tmp" "$list_tmp" && return 1
        fi
        if ! curl -1fsSL 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' -o "$key_tmp" 2>>"$log_tmp" \
            || ! curl -1fsSL 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' -o "$list_tmp" 2>>"$log_tmp"; then
            echo -e "${red}[错误] 下载 Caddy 官方软件源信息失败：${plain}"
            tail -n 15 "$log_tmp" && rm -f "$log_tmp" "$key_tmp" "$list_tmp" && return 1
        fi
        if ! gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg < "$key_tmp" 2>>"$log_tmp"; then
            echo -e "${red}[错误] 导入 Caddy GPG 密钥失败。${plain}"
            rm -f "$log_tmp" "$key_tmp" "$list_tmp" && return 1
        fi
        cp -f "$list_tmp" /etc/apt/sources.list.d/caddy-stable.list
        chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
        if ! apt-get update -y >>"$log_tmp" 2>&1 || ! DEBIAN_FRONTEND=noninteractive apt-get install -y caddy >>"$log_tmp" 2>&1; then
            echo -e "${red}[错误] Caddy 安装失败：${plain}"
            tail -n 20 "$log_tmp" && rm -f "$log_tmp" "$key_tmp" "$list_tmp" && return 1
        fi
    elif [ "$PKG_MGR" = "dnf" ]; then
        if ! dnf install -y dnf-plugins-core >"$log_tmp" 2>&1 \
            || ! dnf copr enable -y @caddy/caddy >>"$log_tmp" 2>&1 \
            || ! dnf install -y caddy >>"$log_tmp" 2>&1; then
            echo -e "${red}[错误] Caddy 安装失败：${plain}"
            tail -n 20 "$log_tmp" && rm -f "$log_tmp" "$key_tmp" "$list_tmp" && return 1
        fi
    else
        if ! yum install -y yum-plugin-copr >"$log_tmp" 2>&1 \
            || ! yum copr enable -y @caddy/caddy >>"$log_tmp" 2>&1 \
            || ! yum install -y caddy >>"$log_tmp" 2>&1; then
            echo -e "${red}[错误] Caddy 安装失败：${plain}"
            tail -n 20 "$log_tmp" && rm -f "$log_tmp" "$key_tmp" "$list_tmp" && return 1
        fi
    fi

    rm -f "$log_tmp" "$key_tmp" "$list_tmp"
    ensure_caddy_enabled || echo -e "${yellow}[警告] Caddy 已安装，但开机自启校验未通过，请检查 systemctl status caddy。${plain}"
    return 0
}

# 从 GitHub 仓库拉取静态网页（失败时使用内置极简兜底页）
# 参数: $1=是否强制刷新(1=强制覆盖, 0=仅缺失时拉取)
ensure_static_site_files() {
    local force_refresh="${1:-0}"

    mkdir -p "$SITE_ROOT"
    chmod 755 /var/www "$SITE_ROOT" 2>/dev/null || true

    if [ ! -f "${SITE_ROOT}/robots.txt" ]; then
        cat > "${SITE_ROOT}/robots.txt" <<'EOF'
User-agent: *
Allow: /
EOF
    fi

    if [ ! -f "${SITE_ROOT}/index.html" ] || [ "$force_refresh" = "1" ]; then
        local tmp_html
        tmp_html=$(mktemp)
        echo -e "状态: ${yellow}正在从 GitHub 拉取最新静态网页...${plain}"
        if curl -fsSLm15 "$SITE_HTML_URL" -o "$tmp_html" 2>/dev/null && grep -qiE '<!doctype html|<html' "$tmp_html"; then
            mv -f "$tmp_html" "${SITE_ROOT}/index.html"
            echo -e "${green}[成功] 已部署 GitHub 远程静态网页。${plain}"
        else
            rm -f "$tmp_html"
            echo -e "${yellow}[提示] 远程网页拉取失败，已启用内置极简兜底页面。${plain}"
            cat > "${SITE_ROOT}/index.html" <<'EOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Workspace · Documentation</title>
  <style>
    body { font-family: system-ui, -apple-system, sans-serif; max-width: 720px; margin: 60px auto; padding: 0 24px; color: #1e293b; line-height: 1.75; }
    h1 { border-bottom: 2px solid #2563eb; padding-bottom: 10px; font-size: 1.5rem; }
    p { color: #475569; }
  </style>
</head>
<body>
  <h1>Personal Workspace</h1>
  <p>Static archive for development notes, configuration snippets, and frontend references.</p>
</body>
</html>
EOF
        fi
    fi

    chmod 644 "${SITE_ROOT}/index.html" "${SITE_ROOT}/robots.txt"
}

get_caddy_site_hosts() {
    local file="${1:-$CADDY_FILE}"
    [ -f "$file" ] || return 0
    local raw=""
    if command -v caddy >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        raw=$(caddy adapt --config "$file" 2>/dev/null \
            | jq -r '.. | objects | .host? | arrays | .[]' 2>/dev/null || true)
    fi
    if [ -z "$raw" ]; then
        raw=$(awk '
            /^[[:space:]]*#/ { next }
            { line=$0; sub(/#.*/, "", line) }
            line ~ /^[[:space:]]*(https?:\/\/)?([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}([[:space:],{]|$)/ {
                gsub(/\{.*/, "", line)
                n=split(line, arr, /[[:space:],]+/)
                for (i=1; i<=n; i++) {
                    tok=arr[i]
                    sub(/^https?:\/\//, "", tok)
                    sub(/:[0-9]+$/, "", tok)
                    if (tok ~ /^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}$/) print tolower(tok)
                }
            }
        ' "$file" 2>/dev/null || true)
    fi
    [ -n "$raw" ] && printf '%s\n' "$raw" | tr '[:upper:]' '[:lower:]' | awk '!seen[$0]++'
}

is_caddy_single_xmgr_site() {
    local file="${1:-$CADDY_FILE}"
    [ -f "$file" ] || return 1
    grep -q "# Managed by xmgr" "$file" 2>/dev/null || return 1
    if grep -qE '^[[:space:]]*(import|reverse_proxy)[[:space:]]' "$file" 2>/dev/null; then
        return 1
    fi
    local hosts=()
    mapfile -t hosts < <(get_caddy_site_hosts "$file")
    [ ${#hosts[@]} -le 1 ]
}

detect_prod_web_stack() {
    local tags=()
    if [ -d /opt/1panel ] || [ -d /www/server/panel ]; then
        tags+=("1Panel/宝塔面板")
    fi
    if [ -f /etc/nginx/sites-enabled/n8n ] || [ -f /etc/nginx/sites-available/n8n ]; then
        tags+=("n8n_install")
    fi
    if [ -f /etc/nginx/conf.d/rate_limit.conf ] || [ -f /etc/nginx/conf.d/fastcgi_cache.conf ]; then
        tags+=("lnmp_install(含 rate_limit/fastcgi_cache)")
    fi
    if command -v nginx >/dev/null 2>&1; then
        local nginx_sites
        nginx_sites=$(find /etc/nginx/sites-enabled -maxdepth 1 \( -type l -o -type f \) ! -name 'default' 2>/dev/null | wc -l | tr -d '[:space:]')
        if [ "${nginx_sites:-0}" -ge 2 ]; then
            tags+=("多站 Nginx(${nginx_sites}个)")
        elif command -v pm2 >/dev/null 2>&1 && [ "${nginx_sites:-0}" -ge 1 ]; then
            tags+=("saas_install(PM2+Nginx)")
        fi
    fi
    if [ -f "$CADDY_FILE" ] && ! is_caddy_single_xmgr_site "$CADDY_FILE"; then
        local ch_count
        ch_count=$(get_caddy_site_hosts "$CADDY_FILE" | wc -l | tr -d '[:space:]')
        if [ "${ch_count:-0}" -ge 2 ]; then
            tags+=("多站 Caddy(${ch_count}个)")
        elif [ "${ch_count:-0}" -eq 1 ]; then
            tags+=("自定义 Caddy")
        fi
    fi
    if [ ${#tags[@]} -gt 0 ]; then
        printf '%s, ' "${tags[@]}" | sed 's/, $//'
        return 0
    fi
    return 1
}

# 多站点 Caddyfile 安全注入/移除 # >>> xmgr-sub 标记段（绝不改动其他站点块）
upsert_caddy_sub_block() {
    local target_domain="$1"
    local sub_token="${2:-}"
    local sub_title="${3:-xmgr-links}"
    [ -f "$CADDY_FILE" ] || return 1

    local title_b64=""
    if [ -n "$sub_token" ]; then
        title_b64=$(printf '%s' "$sub_title" | base64 -w0 2>/dev/null || printf '%s' "$sub_title" | base64 | tr -d '\n')
    fi

    local tmp_caddy
    tmp_caddy=$(mktemp)
    if ! awk -v dom="$(echo "$target_domain" | tr '[:upper:]' '[:lower:]')" \
             -v tok="$sub_token" \
             -v tb64="$title_b64" \
             -v sdir="$SUB_DIR" '
        BEGIN { in_sub=0; inserted=0; depth=0 }
        /^[[:space:]]*# >>> xmgr-sub begin/ { in_sub=1; next }
        /^[[:space:]]*# <<< xmgr-sub end/   { in_sub=0; next }
        in_sub { next }
        {
            print $0
            if (tok != "" && !inserted && depth == 0) {
                raw=$0
                sub(/#.*/, "", raw)
                if (raw !~ /^[[:space:]]*http:\/\// && raw ~ /\{/) {
                    hdr=raw
                    sub(/\{.*/, "", hdr)
                    n=split(hdr, parts, /[[:space:],]+/)
                    for (i=1; i<=n; i++) {
                        h=tolower(parts[i])
                        sub(/^https:\/\//, "", h)
                        sub(/:[0-9]+$/, "", h)
                        if (h == dom) {
                            print "    # >>> xmgr-sub begin"
                            print "    handle /sub/" tok " {"
                            print "        header Content-Type \"text/plain; charset=utf-8\""
                            print "        header Cache-Control \"no-store\""
                            print "        header profile-title \"base64:" tb64 "\""
                            print "        header profile-update-interval \"24\""
                            print "        rewrite * /" tok
                            print "        root * " sdir
                            print "        file_server"
                            print "    }"
                            print "    # <<< xmgr-sub end"
                            inserted=1
                            break
                        }
                    }
                }
            }
            # 粗略跟踪顶层大括号深度，避免在站点块内部误匹配
            clean=$0
            sub(/#.*/, "", clean)
            tmp=clean; opens=gsub(/\{/, "{", tmp)
            tmp=clean; closes=gsub(/\}/, "}", tmp)
            depth += (opens - closes)
            if (depth < 0) depth = 0
        }
        END {
            if (tok != "" && !inserted) exit 2
        }
    ' "$CADDY_FILE" > "$tmp_caddy"; then
        rm -f "$tmp_caddy"
        echo -e "${yellow}[提示] 未在 ${CADDY_FILE} 中定位到站点块 ${target_domain}，已跳过自动注入订阅路由（未修改现有配置）。${plain}"
        return 1
    fi

    if command -v caddy >/dev/null 2>&1; then
        if ! caddy validate --config "$tmp_caddy" --adapter caddyfile >/dev/null 2>&1; then
            rm -f "$tmp_caddy"
            echo -e "${red}[错误] 注入订阅路由后的 Caddyfile 校验未通过，已放弃修改以保护现有站点。${plain}"
            return 1
        fi
    fi

    local bak_file="/var/backups/caddyfile_bak_$(date +%Y%m%d_%H%M%S)"
    mkdir -p /var/backups
    cp -f "$CADDY_FILE" "$bak_file"
    cat "$tmp_caddy" > "$CADDY_FILE"
    rm -f "$tmp_caddy"

    if command -v systemctl >/dev/null 2>&1; then
        if ! systemctl reload caddy >/dev/null 2>&1 && ! systemctl restart caddy >/dev/null 2>&1; then
            echo -e "${red}[错误] Caddy 重载失败，正在从备份回滚...${plain}"
            cp -f "$bak_file" "$CADDY_FILE"
            systemctl reload caddy >/dev/null 2>&1 || systemctl restart caddy >/dev/null 2>&1 || true
            return 1
        fi
    fi
    return 0
}

write_caddyfile() {
    local domain="$1"
    local mode="${2:-standard}"
    local sub_token="${3:-}"
    local bind_ip
    bind_ip=$(get_loopback_ip)

    if [ -f "$CADDY_FILE" ] && ! is_caddy_single_xmgr_site "$CADDY_FILE"; then
        echo -e "${red}[保护] 检测到 ${CADDY_FILE} 包含多站点或非 xmgr 托管配置，已拒绝整文件覆盖以防现有网站失联！${plain}"
        return 1
    fi

    if [ -z "$sub_token" ] && [ -f "$SUB_TOKEN_FILE" ]; then
        local saved_tok
        saved_tok=$(tr -d '[:space:]' < "$SUB_TOKEN_FILE" 2>/dev/null || true)
        if [[ "$saved_tok" =~ ^[a-fA-F0-9]{16,64}$ ]] && [ -f "${SUB_DIR}/${saved_tok}" ]; then
            sub_token="$saved_tok"
        fi
    fi

    local sub_title="xmgr-links"
    if [ -f "${SUB_DIR}/.title" ]; then
        sub_title=$(cat "${SUB_DIR}/.title" 2>/dev/null || echo "xmgr-links")
    fi
    local title_b64
    title_b64=$(printf '%s' "$sub_title" | base64 -w0 2>/dev/null || printf '%s' "$sub_title" | base64 | tr -d '\n')

    mkdir -p /etc/caddy
    if [ -f "$CADDY_FILE" ] && ! grep -q "# Managed by xmgr" "$CADDY_FILE" 2>/dev/null; then
        mkdir -p /var/backups
        cp -f "$CADDY_FILE" "/var/backups/caddyfile_bak_$(date +%Y%m%d_%H%M%S)"
    fi

    local sub_block=""
    if [ -n "$sub_token" ]; then
        sub_block="    handle /sub/${sub_token} {
        header Content-Type \"text/plain; charset=utf-8\"
        header Cache-Control \"no-store\"
        header profile-title \"base64:${title_b64}\"
        header profile-update-interval \"24\"
        rewrite * /${sub_token}
        root * ${SUB_DIR}
        file_server
    }
    handle {
        root * ${SITE_ROOT}
        encode zstd gzip
        file_server
    }"
    else
        sub_block="    root * ${SITE_ROOT}
    encode zstd gzip
    file_server"
    fi

    if [ "$mode" = "takeover" ]; then
        cat > "$CADDY_FILE" <<EOF
# Managed by xmgr (Primary Port Takeover Mode)
{
    https_port 8443
    auto_https disable_redirects
    servers {
        protocols h1 h2
    }
}

${domain} {
    bind ${bind_ip}
${sub_block}
}

http://${domain} {
    redir https://{host}{uri} permanent
}
EOF
    else
        cat > "$CADDY_FILE" <<EOF
# Managed by xmgr (Standard Mode)
${domain} {
${sub_block}
}
EOF
    fi
}

build_vless_link() {
    local uuid="$1" host="$2" port="$3" sni="$4" fp="$5" flow="$6" pbk="$7" sid="$8" name="$9"
    local uri_host="$host"
    [[ "$uri_host" == *:* ]] && uri_host="[${uri_host}]"
    echo "vless://${uuid}@${uri_host}:${port}?encryption=none&flow=$(urlencode "$flow")&security=reality&sni=$(urlencode "$sni")&fp=$(urlencode "$fp")&pbk=$(urlencode "$pbk")&sid=$(urlencode "$sid")&type=tcp&headerType=none#$(urlencode "$name")"
}

generate_subscription_file() {
    local token="$1"
    local title="$2"
    shift 2
    local links=("$@")

    mkdir -p "$SUB_DIR"
    chmod 755 "$SUB_DIR"

    printf '%s\n' "${links[@]}" | base64 -w0 > "${SUB_DIR}/${token}"
    chmod 644 "${SUB_DIR}/${token}"
    printf '%s' "$token" > "$SUB_TOKEN_FILE"
    chmod 600 "$SUB_TOKEN_FILE"
    printf '%s' "$title" > "${SUB_DIR}/.title"
    chmod 644 "${SUB_DIR}/.title"

    find "$SUB_DIR" -maxdepth 1 -type f ! -name '.token' ! -name '.title' ! -name "$token" -delete 2>/dev/null || true
}

reload_caddy_safe() {
    local bak_file="${1:-}"
    if caddy validate --config "$CADDY_FILE" >/dev/null 2>&1; then
        if systemctl reload caddy >/dev/null 2>&1 || systemctl restart caddy >/dev/null 2>&1; then
            return 0
        fi
    fi
    if [ -n "$bak_file" ] && [ -f "$bak_file" ]; then
        cp -f "$bak_file" "$CADDY_FILE"
        systemctl reload caddy >/dev/null 2>&1 || systemctl restart caddy >/dev/null 2>&1 || true
    fi
    return 1
}

setup_caddy_site() {
    local caller="${1:-standalone}"
    SETUP_CADDY_DOMAIN=""
    SETUP_CADDY_TARGET=""
    SETUP_CADDY_TAKEOVER=0

    if [ "$caller" = "standalone" ]; then
        install_deps
        detect_public_ips
    fi

    echo ""
    echo -e "${green}=================================================${plain}"
    echo -e "${green}       自动部署伪装静态站点与 HTTPS 证书         ${plain}"
    echo -e "${green}=================================================${plain}"
    echo -e "提示: 域名需已解析到本机公网 IP（若使用 Cloudflare 请关闭代理小黄云），并确保 80/443 端口已放行。"
    echo ""

    if [ -f "$CADDY_FILE" ] && ! is_caddy_single_xmgr_site "$CADDY_FILE"; then
        echo -e "${red}[保护] 检测到现有 ${CADDY_FILE} 为多站点或自定义配置（非单站 xmgr 托管）。${plain}"
        echo -e "${yellow}为防止覆盖现有站点（如反代应用/其他网站），已安全中止修改 Caddyfile。${plain}"
        if [ -d "$SITE_ROOT" ] && [ -f "${SITE_ROOT}/index.html" ]; then
            read -p "是否仅从 GitHub 刷新 ${SITE_ROOT}/index.html 静态页面？(y/N): " only_html
            if [[ "$only_html" =~ ^[Yy]$ ]]; then
                ensure_static_site_files "1"
            fi
        fi
        return 1
    fi

    if is_port_in_use 80 && ! ss -tlnp 2>/dev/null | grep -E '(:80|\[::\]:80)\s' | grep -q '"caddy"'; then
        echo -e "${red}[错误] 80 端口已被其他程序占用，无法完成自动证书申请。${plain}"
        return 1
    fi

    local xray_holding_443=0
    if is_port_in_use 443; then
        if ss -tlnp 2>/dev/null | grep -E '(:443|\[::\]:443)\s' | grep -q '"xray"'; then
            xray_holding_443=1
        elif ! ss -tlnp 2>/dev/null | grep -E '(:443|\[::\]:443)\s' | grep -q '"caddy"'; then
            echo -e "${red}[错误] 443 端口已被其他程序占用，请先释放后再运行自动建站。${plain}"
            return 1
        fi
    fi

    local def_dom=""
    if [ -f "$CADDY_FILE" ] && grep -q "# Managed by xmgr" "$CADDY_FILE" 2>/dev/null; then
        def_dom=$(grep -oE '^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}' "$CADDY_FILE" 2>/dev/null | head -n 1 || true)
    fi

    local domain=""
    while true; do
        local prompt_dom="请输入已解析到本机的域名或子域名"
        if [ -n "$def_dom" ]; then
            prompt_dom+=" [直接回车沿用: ${def_dom}]"
        else
            prompt_dom+=" (直接回车取消)"
        fi
        read -p "${prompt_dom}: " domain
        domain=${domain:-$def_dom}
        domain=$(echo "$domain" | xargs | tr '[:upper:]' '[:lower:]')
        [ -z "$domain" ] && return 1

        if ! [[ "$domain" =~ ^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}$ ]]; then
            echo -e "${red}[错误] 域名格式无效，请重新输入（例如: site.example.com）。${plain}"
            continue
        fi

        local dom_ip4 dom_ip6 dns_ok=0
        dom_ip4=$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1; exit}')
        dom_ip6=$(getent ahostsv6 "$domain" 2>/dev/null | awk '{print $1; exit}')

        if [ -n "$VPS_IPV4" ] && [ "$dom_ip4" = "$VPS_IPV4" ]; then
            dns_ok=1
        elif [ -n "$VPS_IPV6" ] && [ "$dom_ip6" = "$VPS_IPV6" ]; then
            dns_ok=1
        fi

        if [ $dns_ok -eq 1 ]; then
            echo -e "${green}[通过] DNS 解析校验成功 (${domain} -> ${dom_ip4:-$dom_ip6})。${plain}"
            break
        else
            echo -e "${yellow}[警告] 域名解析 IP (${dom_ip4:-无}/${dom_ip6:-无}) 与本机公网 IP (${VPS_IPV4:-无}/${VPS_IPV6:-无}) 不一致。${plain}"
            read -p "是否仍尝试继续申请证书？(y/N): " force_dns
            [[ "$force_dns" =~ ^[Yy]$ ]] && break
        fi
    done

    install_caddy_pkg || return 1
    ensure_static_site_files "1"

    apply_port_firewall 80
    apply_port_firewall 443

    local lo_ip init_mode init_port
    lo_ip=$(get_loopback_ip)
    if [ $xray_holding_443 -eq 1 ]; then
        init_mode="takeover"
        init_port="8443"
    else
        init_mode="standard"
        init_port="443"
    fi

    write_caddyfile "$domain" "$init_mode"
    if ! caddy validate --config "$CADDY_FILE" >/dev/null 2>&1; then
        echo -e "${red}[错误] Caddy 配置校验失败。${plain}"
        return 1
    fi

    echo -e "状态: ${yellow}正在启动站点并验证 HTTPS 证书（最多等待 45 秒）...${plain}"
    ensure_caddy_enabled || echo -e "${yellow}[警告] 请在部署完成后确认 Caddy 已启用开机自启。${plain}"
    systemctl restart caddy
    if ! systemctl is-active --quiet caddy; then
        echo -e "${red}[错误] Caddy 启动失败，最近日志如下：${plain}"
        journalctl -u caddy -n 15 --no-pager
        return 1
    fi

    local cert_ok=0
    local resolve_ip="$lo_ip"
    [[ "$resolve_ip" == *:* ]] && resolve_ip="[${resolve_ip}]"
    local i
    for (( i=1; i<=22; i++ )); do
        if curl --resolve "${domain}:${init_port}:${resolve_ip}" -fsSI --max-time 3 "https://${domain}:${init_port}" >/dev/null 2>&1; then
            cert_ok=1
            break
        fi
        sleep 2
        printf "."
    done
    echo ""

    if [ $cert_ok -eq 0 ]; then
        echo -e "${red}[失败] 证书签发超时，请检查 80/443 防火墙及域名 DNS 解析。${plain}"
        return 1
    fi

    echo -e "${green}[成功] 站点 https://${domain} 已上线，TLS 证书验证通过！${plain}"
    SETUP_CADDY_DOMAIN="$domain"

    if [ "$caller" = "install" ]; then
        if [ $xray_holding_443 -eq 0 ]; then
            write_caddyfile "$domain" "takeover"
            if caddy validate --config "$CADDY_FILE" >/dev/null 2>&1 && systemctl reload caddy >/dev/null 2>&1; then
                sleep 1
                if ! is_port_in_use 443 && is_port_in_use 8443; then
                    echo -e "自动配置: ${cyan}已将 Web 站点切换至本地 8443，443 主端口已释放给 Xray（80 端口保留用于证书续签）${plain}"
                    SETUP_CADDY_TAKEOVER=1
                    SETUP_CADDY_TARGET=$(format_host_port "$lo_ip" "8443")
                    return 0
                fi
            fi
            write_caddyfile "$domain" "standard"
            systemctl reload caddy >/dev/null 2>&1 || true
            SETUP_CADDY_TAKEOVER=0
            SETUP_CADDY_TARGET=$(format_host_port "$lo_ip" "443")
        else
            SETUP_CADDY_TAKEOVER=1
            SETUP_CADDY_TARGET=$(format_host_port "$lo_ip" "8443")
        fi
    else
        echo -e "${green}[完成] 站点部署/更新成功，请刷新浏览器查看最新页面。${plain}"
    fi
    return 0
}

# ==========================================
# 本地 Web 站点探测与端口迁移
# ==========================================

detect_local_websites() {
    VALID_LOCAL_DOMAINS=()
    LOCAL_WEB_PORT="443"
    LOCAL_PROBE_IP=$(get_loopback_ip)
    ALREADY_MIGRATED=0

    local port443_proc
    port443_proc=$(ss -tlnp 2>/dev/null | awk '/(:443|\[::\]:443)\s/ {print $0}')

    if { [ -z "$port443_proc" ] || echo "$port443_proc" | grep -q '"xray"'; } && is_port_in_use 8443; then
        LOCAL_WEB_PORT="8443"
        ALREADY_MIGRATED=1
        if ss -tln 2>/dev/null | grep -qE '(127\.0\.0\.1:8443|0\.0\.0\.0:8443)\s'; then
            LOCAL_PROBE_IP="127.0.0.1"
        else
            LOCAL_PROBE_IP="::1"
        fi
    elif [ -n "$port443_proc" ] && ! echo "$port443_proc" | grep -q '"xray"'; then
        LOCAL_WEB_PORT="443"
        ALREADY_MIGRATED=0
        if ss -tln 2>/dev/null | grep -qE '(127\.0\.0\.1:443|0\.0\.0\.0:443|\*:443)\s'; then
            LOCAL_PROBE_IP="127.0.0.1"
        else
            LOCAL_PROBE_IP="::1"
        fi
    else
        return 1
    fi

    local candidates=()

    if command -v nginx >/dev/null 2>&1; then
        while IFS= read -r d; do
            candidates+=("$d")
        done < <(nginx -T 2>/dev/null | awk '
        {
            sub(/#.*/, "")
            if ($0 ~ /^[[:space:]]*server_name([[:space:]]|$)/) in_sn=1
            if (in_sn) {
                for (i=1; i<=NF; i++) {
                    if ($i == "server_name") continue
                    if ($i ~ /;/) {
                        gsub(/;/, "", $i)
                        if ($i != "") print $i
                        in_sn=0
                        break
                    }
                    if ($i != "") print $i
                }
            }
        }')
    fi

    if command -v apache2ctl >/dev/null 2>&1 || command -v httpd >/dev/null 2>&1; then
        local ap_cmd
        ap_cmd=$(command -v apache2ctl || command -v httpd)
        while IFS= read -r d; do
            candidates+=("$d")
        done < <("$ap_cmd" -S 2>/dev/null | awk '/namevhost|alias/ {for(i=1;i<=NF;i++) if($i ~ /\./) print $i}' | tr -d '()')
    fi

    if [ -f "$CADDY_FILE" ]; then
        local caddy_domains=""
        if command -v caddy >/dev/null 2>&1; then
            caddy_domains=$(caddy adapt --config "$CADDY_FILE" 2>/dev/null | jq -r '.. | objects | .host? | arrays | .[]' 2>/dev/null || true)
        fi
        if [ -n "$caddy_domains" ]; then
            while IFS= read -r d; do
                candidates+=("$d")
            done <<< "$caddy_domains"
        else
            while IFS= read -r d; do
                candidates+=("$d")
            done < <(grep -oE '^[[:space:]]*(https?://)?([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}' "$CADDY_FILE" | sed -E 's#^https?://##' | xargs -n1 2>/dev/null || true)
        fi
    fi

    local unique_domains=()
    mapfile -t unique_domains < <(printf "%s\n" "${candidates[@]}" \
        | grep -E '^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}$' \
        | grep -viE '^(localhost|example\.com)$' \
        | sort -u)

    [ ${#unique_domains[@]} -eq 0 ] && return 1

    echo ""
    echo -e "${cyan}检测到本机已部署 Web 站点，正在筛选可用伪装域名...${plain}"
    echo ""

    local idx=1
    local dom dom_ip dns_tag
    for dom in "${unique_domains[@]}"; do
        if ! check_reality_sni "$dom" "$LOCAL_PROBE_IP" "$LOCAL_WEB_PORT"; then
            echo -e "  [-] ${dom} (${red}${LAST_CHECK_MSG}${plain})"
            continue
        fi

        dom_ip=$(getent ahostsv4 "$dom" 2>/dev/null | awk '{print $1; exit}')
        [ -z "$dom_ip" ] && dom_ip=$(getent ahostsv6 "$dom" 2>/dev/null | awk '{print $1; exit}')

        if [ -n "$dom_ip" ] && { [ "$dom_ip" = "$VPS_IPV4" ] || [ "$dom_ip" = "$VPS_IPV6" ]; }; then
            dns_tag="${green}DNS直连本机 ✓${plain}"
        elif [ -n "$dom_ip" ]; then
            dns_tag="${yellow}DNS指向 ${dom_ip} (可能套用CDN代理，不推荐) ⚠${plain}"
        else
            dns_tag="${yellow}DNS解析失败 ⚠${plain}"
        fi

        VALID_LOCAL_DOMAINS+=("$dom")
        echo -e "  [${green}${idx}${plain}] ${dom} | ${LAST_CHECK_MSG} | ${dns_tag}"
        ((idx++))
    done

    [ ${#VALID_LOCAL_DOMAINS[@]} -gt 0 ]
}

migrate_local_web_to_8443() {
    local selected_domain="$1"
    local port443_proc
    port443_proc=$(ss -tlnp 2>/dev/null | awk '/(:443|\[::\]:443)\s/ {print $0}')

    if echo "$port443_proc" | grep -q '"caddy"'; then
        if is_caddy_single_xmgr_site "$CADDY_FILE"; then
            local caddy_bak="/var/backups/caddyfile_bak_$(date +%Y%m%d_%H%M%S)"
            mkdir -p /var/backups
            cp -f "$CADDY_FILE" "$caddy_bak"
            write_caddyfile "$selected_domain" "takeover"
            if caddy validate --config "$CADDY_FILE" >/dev/null 2>&1 && systemctl reload caddy >/dev/null 2>&1; then
                ensure_caddy_enabled || true
                sleep 1
                if ! is_port_in_use 443; then
                    echo -e "${green}[成功] Caddy 已自动迁移至本地 8443，443 端口已释放。${plain}"
                    return 0
                fi
            fi
            cp -f "$caddy_bak" "$CADDY_FILE"
            systemctl reload caddy >/dev/null 2>&1 || true
        else
            echo -e "${yellow}[保护] 检测到多站点或自定义 Caddyfile，不自动改写 Caddy 配置，将采用并行兼容模式（不影响原有站点）。${plain}"
        fi
        return 1
    fi

    if [ -d /opt/1panel ] || [ -d /www/server/panel ]; then
        echo -e "${yellow}[提示] 检测到 1Panel / 宝塔面板环境，暂不自动修改面板配置，将采用并行兼容模式（不影响原有网站）。${plain}"
        return 1
    fi

    if ! command -v nginx >/dev/null 2>&1; then
        return 1
    fi

    local bak_dir="/var/backups/xray_nginx_$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$bak_dir"
    cp -a /etc/nginx/. "$bak_dir"/ 2>/dev/null || true

    local files_changed=()
    local f
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        files_changed+=("$f")
        sed -i -E \
            -e 's/(listen[[:space:]]+)(\[::\]:)443([[:space:];])/\1[::1]:8443\3/g' \
            -e 's/(listen[[:space:]]+)(\*:|0\.0\.0\.0:)?443([[:space:];])/\1127.0.0.1:8443\3/g' \
            "$f"
    done < <(grep -rlE 'listen[[:space:]]+(\[::\]:|\*:|0\.0\.0\.0:)?443([[:space:];])' /etc/nginx 2>/dev/null)

    if [ ${#files_changed[@]} -eq 0 ]; then
        return 1
    fi

    if nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1; then
        sleep 1
        if ! is_port_in_use 443; then
            echo -e "${green}[成功] Nginx 已自动迁移至本地 8443（备份: ${bak_dir}），443 端口已交由 Xray 接管。${plain}"
            return 0
        fi
    fi

    cp -a "$bak_dir"/. /etc/nginx/
    nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
    return 1
}

# ==========================================
# 核心功能函数
# ==========================================

# 1. 部署与配置流程
install_xray() {
    clear
    echo -e "${green}=================================================${plain}"
    echo -e "${green}        Xray (VLESS + Reality) 一键部署          ${plain}"
    echo -e "${green}=================================================${plain}"
    echo ""

    install_deps
    enable_bbr
    install_or_update_xray_core "install"
    check_and_optimize_dns "install" || true
    detect_public_ips

    local OLD_PORT=""
    local DEF_SNI=""
    local DEF_NAME="xmgr-links"
    local OLD_SUB_TOKEN=""
    local OLD_HOST_V4=""
    local OLD_HOST_V6=""
    local OLD_OUT_STRATEGY="AsIs"
    if [ -f "$CACHE_FILE" ]; then
        # shellcheck disable=SC1090
        source "$CACHE_FILE"
        OLD_PORT="${XRAY_PORT:-}"
        DEF_SNI="${XRAY_SNI:-}"
        DEF_NAME="${XRAY_NAME:-$DEF_NAME}"
        OLD_SUB_TOKEN="${XRAY_SUB_TOKEN:-}"
        OLD_HOST_V4="${XRAY_HOST_V4:-}"
        OLD_HOST_V6="${XRAY_HOST_V6:-}"
        OLD_OUT_STRATEGY="${XRAY_OUT_STRATEGY:-AsIs}"
    fi

    # ---- 步骤 1: 全自动配置最优双栈监听与默认连接地址 ----
    local CONNECT_HOST=""
    local LISTEN_ADDR="0.0.0.0"
    local LISTEN_MODE="single"
    local IS_DUAL_STACK=0

    echo ""
    if [ -n "$VPS_IPV4" ] && [ -n "$VPS_IPV6" ]; then
        IS_DUAL_STACK=1
        CONNECT_HOST="$VPS_IPV4"
        if [ "$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 1)" = "0" ]; then
            LISTEN_ADDR="::"
            LISTEN_MODE="single"
            echo -e "网络环境: ${green}双栈网络${plain} (IPv4: ${VPS_IPV4} | IPv6: ${VPS_IPV6}) | 已启用自适应双栈监听 (::)"
        else
            LISTEN_ADDR="0.0.0.0"
            LISTEN_MODE="dual_split"
            echo -e "网络环境: ${green}双栈网络${plain} (IPv4: ${VPS_IPV4} | IPv6: ${VPS_IPV6}) | 已启用双监听 (0.0.0.0 + ::)"
        fi
    elif [ -n "$VPS_IPV4" ]; then
        CONNECT_HOST="$VPS_IPV4"
        LISTEN_ADDR="0.0.0.0"
        echo -e "网络环境: ${green}IPv4 网络${plain} (${VPS_IPV4})"
    elif [ -n "$VPS_IPV6" ]; then
        CONNECT_HOST="$VPS_IPV6"
        LISTEN_ADDR="::"
        echo -e "网络环境: ${green}纯 IPv6 网络${plain} (${VPS_IPV6})"
    else
        read -p "自动获取公网 IP 失败，请输入服务器 IP 或域名: " CONNECT_HOST
        CONNECT_HOST=$(echo "$CONNECT_HOST" | xargs)
        [ -z "$CONNECT_HOST" ] && echo -e "${red}[错误] 连接地址不能为空。${plain}" && exit 1
        [[ "$CONNECT_HOST" == *:* ]] && LISTEN_ADDR="::"
    fi

    # ---- 步骤 2: 自动探测本地站点 / 引导建站 / 外部 SNI ----
    local SNI=""
    local TARGET_ADDR=""
    local PORT=""
    local USE_LOCAL_SITE=0
    local TAKEOVER_443=0
    local USING_LOCAL_CADDY=0

    if detect_local_websites; then
        local ext_opt=$(( ${#VALID_LOCAL_DOMAINS[@]} + 1 ))
        echo -e "  [${green}${ext_opt}${plain}] 不使用本地站点，改用外部伪装域名"
        echo ""
        local sel
        while true; do
            read -p "请选择要使用的本地伪装域名序号 [直接回车选 1]: " sel
            sel=${sel:-1}
            if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "$ext_opt" ]; then
                break
            fi
            echo -e "${red}[错误] 请输入 1-${ext_opt} 之间的序号。${plain}"
        done

        if [ "$sel" -lt "$ext_opt" ]; then
            USE_LOCAL_SITE=1
            SNI="${VALID_LOCAL_DOMAINS[$((sel - 1))]}"

            if [ -f "$CADDY_FILE" ] && is_caddy_single_xmgr_site "$CADDY_FILE"; then
                ensure_static_site_files "0"
            fi

            local active_local_port="$LOCAL_WEB_PORT"
            if [ "$ALREADY_MIGRATED" -eq 1 ]; then
                TAKEOVER_443=1
                active_local_port="8443"
                TARGET_ADDR=$(format_host_port "$LOCAL_PROBE_IP" "8443")
            else
                local port443_proc
                port443_proc=$(ss -tlnp 2>/dev/null | awk '/(:443|\[::\]:443)\s/ {print $0}')
                if echo "$port443_proc" | grep -q '"caddy"' && is_caddy_single_xmgr_site "$CADDY_FILE"; then
                    if migrate_local_web_to_8443 "$SNI"; then
                        TAKEOVER_443=1
                        active_local_port="8443"
                        TARGET_ADDR=$(format_host_port "$LOCAL_PROBE_IP" "8443")
                    else
                        active_local_port="443"
                        TARGET_ADDR=$(format_host_port "$LOCAL_PROBE_IP" "443")
                    fi
                elif echo "$port443_proc" | grep -q '"caddy"' && [ -f "$CADDY_FILE" ]; then
                    echo ""
                    echo -e "${yellow}[保护] 检测到多站点或自定义 Caddyfile，已自动采用并行兼容模式（保留 Caddy 监听 80/443，Xray 使用自选/随机高位端口）。${plain}"
                    active_local_port="443"
                    TARGET_ADDR=$(format_host_port "$LOCAL_PROBE_IP" "443")
                elif [ -d /opt/1panel ] || [ -d /www/server/panel ]; then
                    echo ""
                    echo -e "${yellow}[提示] 检测到 1Panel / 宝塔面板环境，暂不自动修改面板配置，将采用并行兼容模式（不影响原有网站）。${plain}"
                    active_local_port="443"
                    TARGET_ADDR=$(format_host_port "$LOCAL_PROBE_IP" "443")
                else
                    local prod_stack=""
                    prod_stack=$(detect_prod_web_stack || true)
                    echo ""
                    if [ -n "$prod_stack" ]; then
                        echo -e "${red}[高风险警告] 检测到生产建站环境: ${prod_stack}${plain}"
                        echo -e "${red}若强行接管 443，将导致以下后果：${plain}"
                        echo -e "  - Nginx 获取的所有访客 IP 变为 ${yellow}127.0.0.1${plain}（破坏 lnmp rate_limit / fail2ban，n8n/saas 日志失真）"
                        echo -e "  - 后续运行 n8n/saas/lnmp 用 certbot --nginx 新增站点将因 443 被占用而失败"
                        echo -e "  - HTTP/3 (QUIC / UDP 443) 会失效"
                    else
                        echo -e "${yellow}[提示] 若接管 443 端口，Nginx 获取的访客真实 IP 将变为 127.0.0.1，且 HTTP/3 会失效。${plain}"
                    fi
                    echo -e "（强烈建议选 ${green}N${plain}：完全不改动现有网站配置，Xray 可自定义或使用随机高位端口回落本机 443）"
                    read -p "是否仍强行接管 443 端口？(y/N): " take_443
                    if [[ "$take_443" =~ ^[Yy]$ ]] && migrate_local_web_to_8443 "$SNI"; then
                        TAKEOVER_443=1
                        active_local_port="8443"
                        if ss -tln 2>/dev/null | grep -q "127.0.0.1:8443"; then
                            TARGET_ADDR="127.0.0.1:8443"
                        else
                            TARGET_ADDR="[::1]:8443"
                        fi
                    else
                        active_local_port="443"
                        TARGET_ADDR=$(format_host_port "$LOCAL_PROBE_IP" "443")
                    fi
                fi
            fi

            if ss -tlnp 2>/dev/null | grep -E "(:${active_local_port}|\[::\]:${active_local_port}|127\.0\.0\.1:${active_local_port}|\[::1\]:${active_local_port})\s" | grep -q '"caddy"'; then
                USING_LOCAL_CADDY=1
                ensure_caddy_enabled || echo -e "${red}[警告] 检测到本地 Caddy 未能确认开机自启，请留意重启后可能影响 Reality 连接！${plain}"
            fi
        fi
    else
        echo ""
        echo -e "${cyan}当前服务器未检测到网站，请选择伪装方式：${plain}"
        echo -e "  [${green}1${plain}] 我有域名，自动部署伪装网站与 HTTPS 证书（最稳抗封锁，推荐）"
        echo -e "  [${green}2${plain}] 暂时没有域名，使用外部合规网站作为伪装目标"
        local site_plan
        read -p "请选择 [默认: 1]: " site_plan
        site_plan=${site_plan:-1}

        if [ "$site_plan" = "1" ]; then
            if setup_caddy_site "install"; then
                USE_LOCAL_SITE=1
                USING_LOCAL_CADDY=1
                SNI="$SETUP_CADDY_DOMAIN"
                TARGET_ADDR="$SETUP_CADDY_TARGET"
                TAKEOVER_443="$SETUP_CADDY_TAKEOVER"
                ensure_caddy_enabled || true
            else
                echo -e "${yellow}[提示] 自动建站未完成，将转为使用外部伪装域名。${plain}"
            fi
        fi
    fi

    if [ -z "$SNI" ]; then
        local DEF_EXT_SNI="www.bing.com"
        if [ -n "$DEF_SNI" ]; then
            local is_local_skip=0
            local ld
            for ld in "${VALID_LOCAL_DOMAINS[@]}"; do
                [ "$DEF_SNI" = "$ld" ] && is_local_skip=1 && break
            done
            [ $is_local_skip -eq 0 ] && DEF_EXT_SNI="$DEF_SNI"
        fi

        echo ""
        echo -e "${yellow}[提示] 请输入一个支持 TLS 1.3 的常见合规网站域名（如同地区云厂商/门户/工具站）。${plain}"
        while true; do
            read -p "$(echo -e "请输入外部伪装域名 (SNI) [默认: ${green}${DEF_EXT_SNI}${plain}]: ")" SNI
            SNI=${SNI:-$DEF_EXT_SNI}
            SNI=$(echo "$SNI" | xargs)
            if [ -z "$SNI" ]; then
                echo -e "${red}[错误] 伪装域名不能为空。${plain}"
                continue
            fi
            echo -e "正在检测 ${SNI} 是否符合要求..."
            if check_reality_sni "$SNI"; then
                echo -e "${green}[通过] ${SNI} -> ${LAST_CHECK_MSG}${plain}"
                TARGET_ADDR="${SNI}:443"
                break
            else
                echo -e "${red}[不推荐] ${SNI}: ${LAST_CHECK_MSG}${plain}"
                read -p "仍要强制使用该域名吗？(y/N): " force_sni
                if [[ "$force_sni" =~ ^[Yy]$ ]]; then
                    TARGET_ADDR="${SNI}:443"
                    break
                fi
                SNI=""
            fi
        done
    fi

    # ---- 步骤 2b: 节点连接地址策略（优先走域名，双栈拆分独立 IPv4 / IPv6 节点） ----
    local HOST_V4=""
    local HOST_V6=""
    if [ "$IS_DUAL_STACK" -eq 1 ]; then
        echo ""
        echo -e "${cyan}双栈链接策略: 拆分为 IPv4 / IPv6 两条独立链接（sni 始终走 ${SNI}）${plain}"

        local rec_base=""
        local rec_v4=""
        local rec_v6=""
        if [ "$USE_LOCAL_SITE" -eq 1 ]; then
            if [[ "$SNI" == *.*.* ]]; then
                rec_base="${SNI#*.}"
            else
                rec_base="$SNI"
            fi
            rec_v4="v4.${rec_base}"
            rec_v6="v6.${rec_base}"

            if is_domain_v4_only_for_vps "$SNI"; then
                HOST_V4="$SNI"
            fi
            if is_domain_v6_only_for_vps "$SNI"; then
                HOST_V6="$SNI"
            fi

            local base_candidates=("$rec_base" "$SNI")
            local base
            for base in "${base_candidates[@]}"; do
                if [ -z "$HOST_V4" ] && is_domain_v4_only_for_vps "v4.${base}"; then
                    HOST_V4="v4.${base}"
                fi
                if [ -z "$HOST_V6" ] && is_domain_v6_only_for_vps "v6.${base}"; then
                    HOST_V6="v6.${base}"
                fi
            done
        fi

        # 复用上次自定义且仍有效的专属域名
        if [ -z "$HOST_V4" ] && [[ "$OLD_HOST_V4" =~ ^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}$ ]] && is_domain_v4_only_for_vps "$OLD_HOST_V4"; then
            HOST_V4="$OLD_HOST_V4"
        fi
        if [ -z "$HOST_V6" ] && [[ "$OLD_HOST_V6" =~ ^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}$ ]] && is_domain_v6_only_for_vps "$OLD_HOST_V6"; then
            HOST_V6="$OLD_HOST_V6"
        fi

        [ -n "$HOST_V4" ] && echo -e "  IPv4 节点: ${green}${HOST_V4}${plain} (已自动匹配仅 A 记录域名 ✓)"
        [ -n "$HOST_V6" ] && echo -e "  IPv6 节点: ${green}${HOST_V6}${plain} (已自动匹配仅 AAAA 记录域名 ✓)"

        if [ -z "$HOST_V4" ] || [ -z "$HOST_V6" ]; then
            local disp_v4="${HOST_V4:-$VPS_IPV4}"
            local disp_v6="${HOST_V6:-$VPS_IPV6}"
            echo ""
            if [ -n "$rec_v4" ]; then
                echo -e "  提示: 若想两条链接都走域名，只需在 DNS 面板添加灰云记录（无需建站或申请证书）："
                [ -z "$HOST_V4" ] && echo -e "    ${cyan}${rec_v4}${plain} -> ${green}A ${VPS_IPV4}${plain}"
                [ -z "$HOST_V6" ] && echo -e "    ${cyan}${rec_v6}${plain} -> ${green}AAAA ${VPS_IPV6}${plain}"
                echo ""
                echo -e "  [${green}1${plain}] 免配解析，直接使用 IPv4=${disp_v4} / IPv6=${disp_v6}（立即可用，默认）"
                echo -e "  [${green}2${plain}] 使用默认子域名 ${HOST_V4:-$rec_v4} / ${HOST_V6:-$rec_v6}（需已添加上述 DNS 解析）"
                echo -e "  [${green}3${plain}] 手动输入其他专属 v4 / v6 子域名"
                local ds_choice
                read -p "  请选择 [默认: 1]: " ds_choice
                ds_choice=${ds_choice:-1}
            else
                echo -e "  [${green}1${plain}] 免配解析，直接使用 IPv4=${disp_v4} / IPv6=${disp_v6}（立即可用，默认）"
                echo -e "  [${green}2${plain}] 手动输入专属 v4 / v6 子域名（仅 A / 仅 AAAA 记录）"
                local ds_choice
                read -p "  请选择 [默认: 1]: " ds_choice
                ds_choice=${ds_choice:-1}
            fi

            if [ "$ds_choice" = "2" ] && [ -n "$rec_v4" ]; then
                while true; do
                    local ok_v4=1 ok_v6=1
                    if [ -z "$HOST_V4" ]; then
                        if is_domain_v4_only_for_vps "$rec_v4"; then
                            HOST_V4="$rec_v4"
                            echo -e "  ${green}[通过] ${rec_v4} 仅解析到本机 IPv4 (${VPS_IPV4})${plain}"
                        else
                            ok_v4=0
                            echo -e "  ${yellow}[未就绪] ${rec_v4} 当前解析 (${DOM_IP4:-无}/${DOM_IP6:-无}) 并非仅指向本机 IPv4 (${VPS_IPV4})${plain}"
                        fi
                    fi
                    if [ -z "$HOST_V6" ]; then
                        if is_domain_v6_only_for_vps "$rec_v6"; then
                            HOST_V6="$rec_v6"
                            echo -e "  ${green}[通过] ${rec_v6} 仅解析到本机 IPv6 (${VPS_IPV6})${plain}"
                        else
                            ok_v6=0
                            echo -e "  ${yellow}[未就绪] ${rec_v6} 当前解析 (${DOM_IP4:-无}/${DOM_IP6:-无}) 并非仅指向本机 IPv6 (${VPS_IPV6})${plain}"
                        fi
                    fi
                    if [ "$ok_v4" -eq 1 ] && [ "$ok_v6" -eq 1 ]; then
                        break
                    fi
                    read -p "  请添加/等待 DNS 生效后 [直接回车重测 / 输入 n 改用裸 IP / 输入 y 强用默认子域名]: " retry_rec
                    if [[ "$retry_rec" =~ ^[Nn]$ ]]; then
                        break
                    elif [[ "$retry_rec" =~ ^[Yy]$ ]]; then
                        [ -z "$HOST_V4" ] && HOST_V4="$rec_v4"
                        [ -z "$HOST_V6" ] && HOST_V6="$rec_v6"
                        break
                    fi
                done
            elif { [ -n "$rec_v4" ] && [ "$ds_choice" = "3" ]; } || { [ -z "$rec_v4" ] && [ "$ds_choice" = "2" ]; }; then
                if [ -z "$HOST_V4" ]; then
                    local custom_v4=""
                    while true; do
                        read -p "$(echo -e "  IPv4 专属域名(仅 A 记录，如 v4.example.com) [回车用裸 IP: ${green}${VPS_IPV4}${plain}]: ")" custom_v4
                        custom_v4=$(echo "$custom_v4" | xargs | tr '[:upper:]' '[:lower:]')
                        [ -z "$custom_v4" ] && break
                        if ! [[ "$custom_v4" =~ ^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}$ ]]; then
                            echo -e "  ${red}[错误] 域名格式无效，请重新输入。${plain}"
                            continue
                        fi
                        if is_domain_v4_only_for_vps "$custom_v4"; then
                            HOST_V4="$custom_v4"
                            echo -e "  ${green}[通过] ${HOST_V4} 仅解析到本机 IPv4 (${VPS_IPV4})${plain}"
                            break
                        else
                            echo -e "  ${yellow}[警告] ${custom_v4} 解析结果 (${DOM_IP4:-无}/${DOM_IP6:-无}) 并非仅指向本机 IPv4 (${VPS_IPV4})${plain}"
                            read -p "  仍强制使用该域名吗？(y/N): " force_v4
                            if [[ "$force_v4" =~ ^[Yy]$ ]]; then
                                HOST_V4="$custom_v4"
                                break
                            fi
                        fi
                    done
                fi
                if [ -z "$HOST_V6" ]; then
                    local custom_v6=""
                    while true; do
                        read -p "$(echo -e "  IPv6 专属域名(仅 AAAA 记录，如 v6.example.com) [回车用裸 IP: ${green}${VPS_IPV6}${plain}]: ")" custom_v6
                        custom_v6=$(echo "$custom_v6" | xargs | tr '[:upper:]' '[:lower:]')
                        [ -z "$custom_v6" ] && break
                        if ! [[ "$custom_v6" =~ ^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}$ ]]; then
                            echo -e "  ${red}[错误] 域名格式无效，请重新输入。${plain}"
                            continue
                        fi
                        if is_domain_v6_only_for_vps "$custom_v6"; then
                            HOST_V6="$custom_v6"
                            echo -e "  ${green}[通过] ${HOST_V6} 仅解析到本机 IPv6 (${VPS_IPV6})${plain}"
                            break
                        else
                            echo -e "  ${yellow}[警告] ${custom_v6} 解析结果 (${DOM_IP4:-无}/${DOM_IP6:-无}) 并非仅指向本机 IPv6 (${VPS_IPV6})${plain}"
                            read -p "  仍强制使用该域名吗？(y/N): " force_v6
                            if [[ "$force_v6" =~ ^[Yy]$ ]]; then
                                HOST_V6="$custom_v6"
                                break
                            fi
                        fi
                    done
                fi
            fi

            [ -z "$HOST_V4" ] && HOST_V4="$VPS_IPV4"
            [ -z "$HOST_V6" ] && HOST_V6="$VPS_IPV6"
        fi

        CONNECT_HOST="$HOST_V4"
    elif [ "$USE_LOCAL_SITE" -eq 1 ]; then
        resolve_domain_ips "$SNI"
        if [ -n "$VPS_IPV4" ] && [ "$DOM_IP4" = "$VPS_IPV4" ]; then
            CONNECT_HOST="$SNI"
            echo -e "链接策略: ${cyan}优先走域名 (${CONNECT_HOST})${plain}"
        elif [ -n "$VPS_IPV6" ] && [ "$DOM_IP6" = "$VPS_IPV6" ]; then
            CONNECT_HOST="$SNI"
            echo -e "链接策略: ${cyan}优先走域名 (${CONNECT_HOST})${plain}"
        fi
    fi

    # ---- 步骤 2c: 服务端出站 IP 优先级（针对 Google IPv4 绕路 / IPv6 更快的场景） ----
    local OUT_STRATEGY="AsIs"
    check_and_optimize_outbound "install" "$OLD_OUT_STRATEGY"

    # ---- 步骤 3: 默认检测冲突并随机生成/推荐端口，同时支持用户手动指定 ----
    local DEF_PORT=""
    if [ "$TAKEOVER_443" -eq 1 ] && is_port_available_for_xray 443; then
        DEF_PORT=443
    elif [ -n "$OLD_PORT" ] && [ "$OLD_PORT" != "80" ] && ! { [ "$USE_LOCAL_SITE" -eq 1 ] && [ "$OLD_PORT" = "8443" ]; } && is_port_available_for_xray "$OLD_PORT"; then
        DEF_PORT="$OLD_PORT"
    else
        DEF_PORT=$(random_high_port)
    fi

    echo ""
    while true; do
        read -p "$(echo -e "请输入 Xray 监听端口 [默认: ${green}${DEF_PORT}${plain}]: ")" PORT
        PORT=${PORT:-$DEF_PORT}
        PORT=$(echo "$PORT" | xargs)
        if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
            echo -e "${red}[错误] 请输入 1-65535 之间的数字。${plain}"
            continue
        fi
        if [ "$PORT" = "80" ]; then
            echo -e "${red}[错误] 80 端口需预留给 Web 服务与证书续签，请更换其他端口。${plain}"
            continue
        fi
        if [ "$USE_LOCAL_SITE" -eq 1 ] && [ "$PORT" = "8443" ]; then
            echo -e "${red}[错误] 8443 端口已被本地伪装站点占用，请更换其他端口。${plain}"
            continue
        fi
        if ! is_port_available_for_xray "$PORT"; then
            echo -e "${red}[错误] 端口 ${PORT} 已被系统其他程序占用，请更换。${plain}"
            continue
        fi
        break
    done

    # ---- 步骤 4: 节点备注名称 ----
    echo ""
    read -p "$(echo -e "请输入节点备注名称 [默认: ${green}${DEF_NAME}${plain}]: ")" LINK_NAME
    LINK_NAME=${LINK_NAME:-$DEF_NAME}
    LINK_NAME=$(echo "$LINK_NAME" | xargs)
    [ -z "$LINK_NAME" ] && LINK_NAME="xmgr-links"

    # ---- 步骤 5: 生成高兼容配置并启动服务 ----
    echo ""
    echo -e "状态: ${yellow}正在生成密钥与配置文件...${plain}"

    local UUID SHORT_ID KEYS PRIVATE_KEY PUBLIC_KEY
    UUID=$(xray uuid)
    SHORT_ID=$(openssl rand -hex 8)
    KEYS=$(xray x25519)
    PRIVATE_KEY=$(echo "$KEYS" | awk -F': *' '/^Private/ {print $2; exit}')
    PUBLIC_KEY=$(echo "$KEYS" | awk -F': *' '/^(Public|Password)/ {print $2; exit}')

    if [ -z "$UUID" ] || [ -z "$PRIVATE_KEY" ] || [ -z "$PUBLIC_KEY" ]; then
        echo -e "${red}[错误] 核心密钥生成失败，部署中止。${plain}"
        exit 1
    fi

    local NETWORK_TYPE="raw"
    local FLOW_VAL="xtls-rprx-vision"
    local FP="chrome"

    mkdir -p "$CONFIG_DIR"

    jq -n \
        --arg mode "$LISTEN_MODE" \
        --arg listen "$LISTEN_ADDR" \
        --argjson port "$PORT" \
        --arg uuid "$UUID" \
        --arg flow "$FLOW_VAL" \
        --arg network "$NETWORK_TYPE" \
        --arg target "$TARGET_ADDR" \
        --arg sni "$SNI" \
        --arg priv "$PRIVATE_KEY" \
        --arg sid "$SHORT_ID" \
        --arg out_strategy "$OUT_STRATEGY" \
        '(
          {
            port: $port,
            protocol: "vless",
            settings: {
              clients: [
                { id: $uuid, flow: $flow }
              ],
              decryption: "none"
            },
            streamSettings: {
              network: $network,
              security: "reality",
              realitySettings: {
                show: false,
                target: $target,
                xver: 0,
                serverNames: [$sni],
                privateKey: $priv,
                maxTimeDiff: 300000,
                shortIds: [$sid]
              }
            },
            sniffing: {
              enabled: true,
              destOverride: ["http", "tls", "quic"],
              routeOnly: true
            }
          }
        ) as $base |
        {
          log: { loglevel: "warning" },
          inbounds: (
            if $mode == "dual_split" then
              [
                ($base + { tag: "vless-v4", listen: "0.0.0.0" }),
                ($base + { tag: "vless-v6", listen: "::" })
              ]
            else
              [ ($base + { listen: $listen }) ]
            end
          ),
          outbounds: (
            if $out_strategy == "AsIs" then
              [ { protocol: "freedom", tag: "direct" } ]
            else
              [ { protocol: "freedom", tag: "direct", streamSettings: { sockopt: { domainStrategy: $out_strategy } } } ]
            end
          )
        }' > "$CONFIG_FILE"

    chmod 644 "$CONFIG_FILE"

    if ! xray run -test -c "$CONFIG_FILE" >/dev/null 2>&1; then
        echo -e "${red}[错误] 配置文件校验未通过：${plain}"
        xray run -test -c "$CONFIG_FILE"
        exit 1
    fi

    apply_port_firewall "$PORT" "$OLD_PORT"

    if [ "$USING_LOCAL_CADDY" -eq 1 ]; then
        ensure_caddy_enabled || echo -e "${red}[警告] 本地 Caddy 自启状态异常，请重启前执行: systemctl enable --now caddy${plain}"
        configure_xray_caddy_ordering 1
    else
        configure_xray_caddy_ordering 0
    fi

    # 若本地 Caddy 存在，生成随机路径 Base64 订阅（单站托管用整文件，多站/自定义用标记段精准注入）
    local SUB_TOKEN=""
    local SUB_URL=""
    if [ "$USING_LOCAL_CADDY" -eq 1 ] && [ -f "$CADDY_FILE" ]; then
        if [[ "$OLD_SUB_TOKEN" =~ ^[a-fA-F0-9]{16,64}$ ]]; then
            SUB_TOKEN="$OLD_SUB_TOKEN"
        elif [ -f "$SUB_TOKEN_FILE" ]; then
            local saved_tok
            saved_tok=$(tr -d '[:space:]' < "$SUB_TOKEN_FILE" 2>/dev/null || true)
            [[ "$saved_tok" =~ ^[a-fA-F0-9]{16,64}$ ]] && SUB_TOKEN="$saved_tok"
        fi
        [ -z "$SUB_TOKEN" ] && SUB_TOKEN=$(openssl rand -hex 16)

        local sub_links=()
        if [ -n "$HOST_V4" ] && [ -n "$HOST_V6" ]; then
            sub_links+=("$(build_vless_link "$UUID" "$HOST_V4" "$PORT" "$SNI" "$FP" "$FLOW_VAL" "$PUBLIC_KEY" "$SHORT_ID" "${LINK_NAME}-IPv4")")
            sub_links+=("$(build_vless_link "$UUID" "$HOST_V6" "$PORT" "$SNI" "$FP" "$FLOW_VAL" "$PUBLIC_KEY" "$SHORT_ID" "${LINK_NAME}-IPv6")")
        else
            sub_links+=("$(build_vless_link "$UUID" "$CONNECT_HOST" "$PORT" "$SNI" "$FP" "$FLOW_VAL" "$PUBLIC_KEY" "$SHORT_ID" "$LINK_NAME")")
        fi

        generate_subscription_file "$SUB_TOKEN" "$LINK_NAME" "${sub_links[@]}"
        if is_caddy_single_xmgr_site "$CADDY_FILE"; then
            local caddy_mode="standard"
            [ "$TAKEOVER_443" -eq 1 ] && caddy_mode="takeover"
            local caddy_bak="/var/backups/caddyfile_bak_$(date +%Y%m%d_%H%M%S)"
            mkdir -p /var/backups
            cp -f "$CADDY_FILE" "$caddy_bak"
            if write_caddyfile "$SNI" "$caddy_mode" "$SUB_TOKEN" && reload_caddy_safe "$caddy_bak"; then
                SUB_URL="https://${SNI}/sub/${SUB_TOKEN}"
            else
                echo -e "${yellow}[提示] Caddy 订阅路由重载失败，已回滚 Caddyfile，节点直连不受影响。${plain}"
                SUB_TOKEN=""
            fi
        else
            if upsert_caddy_sub_block "$SNI" "$SUB_TOKEN" "$LINK_NAME"; then
                SUB_URL="https://${SNI}/sub/${SUB_TOKEN}"
                echo -e "${green}[成功] 已在多站 Caddyfile 的 ${SNI} 块内精准注入订阅路由（其他站点未做任何改动）。${plain}"
            else
                echo -e "${yellow}[提示] 多站 Caddyfile 未写入订阅路由，节点直连链接不受影响。${plain}"
                SUB_TOKEN=""
            fi
        fi
    fi

    systemctl enable xray >/dev/null 2>&1 || true
    if ! systemctl restart xray || ! systemctl is-active --quiet xray; then
        echo -e "${red}[错误] Xray 服务启动失败，最近日志如下：${plain}"
        journalctl -u xray -n 20 --no-pager
        exit 1
    fi

    {
        printf 'XRAY_PORT=%q\n' "$PORT"
        printf 'XRAY_SNI=%q\n' "$SNI"
        printf 'XRAY_NAME=%q\n' "$LINK_NAME"
        printf 'XRAY_UUID=%q\n' "$UUID"
        printf 'XRAY_PBK=%q\n' "$PUBLIC_KEY"
        printf 'XRAY_SID=%q\n' "$SHORT_ID"
        printf 'XRAY_IP=%q\n' "$CONNECT_HOST"
        printf 'XRAY_HOST_V4=%q\n' "$HOST_V4"
        printf 'XRAY_HOST_V6=%q\n' "$HOST_V6"
        printf 'XRAY_SUB_TOKEN=%q\n' "$SUB_TOKEN"
        printf 'XRAY_SUB_URL=%q\n' "$SUB_URL"
        printf 'XRAY_USE_LOCAL_CADDY=%q\n' "$USING_LOCAL_CADDY"
        printf 'XRAY_OUT_STRATEGY=%q\n' "$OUT_STRATEGY"
        printf 'XRAY_FLOW=%q\n' "$FLOW_VAL"
        printf 'XRAY_FP=%q\n' "$FP"
    } > "$CACHE_FILE"
    chmod 600 "$CACHE_FILE"

    echo "-------------------------------------------------"
    echo -e "${green}部署成功！可直接复制下方链接导入任意常用客户端：${plain}"
    echo ""
    show_link
}

# 2. 查看节点信息与订阅链接
show_link() {
    if [ ! -f "$CACHE_FILE" ]; then
        echo -e "${red}[错误] 未找到配置信息，请先运行 xmgr install 进行部署。${plain}"
        exit 1
    fi

    # shellcheck disable=SC1090
    source "$CACHE_FILE"

    local fp_param="${XRAY_FP:-chrome}"
    local flow_param="${XRAY_FLOW:-xtls-rprx-vision}"

    echo -e "${green}=================================================${plain}"
    echo -e "${green}                 Xray 节点配置信息               ${plain}"
    echo -e "${green}=================================================${plain}"
    echo -e " 节点备注  : ${green}${XRAY_NAME}${plain}"
    if [ -n "${XRAY_HOST_V4:-}" ] && [ -n "${XRAY_HOST_V6:-}" ]; then
        echo -e " IPv4 地址 : ${green}${XRAY_HOST_V4}${plain}"
        echo -e " IPv6 地址 : ${green}${XRAY_HOST_V6}${plain}"
    else
        echo -e " 连接地址  : ${green}${XRAY_IP}${plain}"
    fi
    echo -e " 连接端口  : ${green}${XRAY_PORT}${plain}"
    echo -e " 伪装域名  : ${green}${XRAY_SNI}${plain}"
    if [ -n "${XRAY_OUT_STRATEGY:-}" ] && [ "${XRAY_OUT_STRATEGY}" != "AsIs" ]; then
        echo -e " 出站策略  : ${green}${XRAY_OUT_STRATEGY}${plain}"
    fi
    echo -e " 用户 UUID : ${green}${XRAY_UUID}${plain}"
    echo -e " 公钥 PBK  : ${green}${XRAY_PBK}${plain}"
    echo -e " 短身份码  : ${green}${XRAY_SID}${plain}"
    echo -e "${green}=================================================${plain}"

    if [ -n "${XRAY_HOST_V4:-}" ] && [ -n "${XRAY_HOST_V6:-}" ]; then
        local link_v4 link_v6
        link_v4=$(build_vless_link "$XRAY_UUID" "$XRAY_HOST_V4" "$XRAY_PORT" "$XRAY_SNI" "$fp_param" "$flow_param" "$XRAY_PBK" "$XRAY_SID" "${XRAY_NAME}-IPv4")
        link_v6=$(build_vless_link "$XRAY_UUID" "$XRAY_HOST_V6" "$XRAY_PORT" "$XRAY_SNI" "$fp_param" "$flow_param" "$XRAY_PBK" "$XRAY_SID" "${XRAY_NAME}-IPv6")
        echo -e " IPv4 节点链接:"
        echo -e "${yellow}${link_v4}${plain}"
        echo ""
        echo -e " IPv6 节点链接:"
        echo -e "${yellow}${link_v6}${plain}"
    else
        local link
        link=$(build_vless_link "$XRAY_UUID" "$XRAY_IP" "$XRAY_PORT" "$XRAY_SNI" "$fp_param" "$flow_param" "$XRAY_PBK" "$XRAY_SID" "$XRAY_NAME")
        echo -e " 节点链接 (完整复制后导入客户端):"
        echo -e "${yellow}${link}${plain}"
        echo -e "${cyan} 提示: 若当前为旧版缓存且服务器为双栈，重新运行 xmgr install 即可升级为双栈独立链接与订阅。${plain}"
    fi

    if [ -n "${XRAY_SUB_URL:-}" ]; then
        echo ""
        echo -e " Hiddify / 通用订阅链接 (自动包含双栈节点，可在客户端开启 Auto 测速选路):"
        echo -e "${cyan}${XRAY_SUB_URL}${plain}"
    fi
    echo -e "${green}=================================================${plain}"
    echo ""
}

# 3. 单独更新 Xray-core 内核（保留全部密钥与节点配置）
update_xray() {
    echo ""
    local old_ver new_ver
    old_ver=$(xray version 2>/dev/null | head -n 1 || echo "未安装")
    echo -e "当前版本: ${yellow}${old_ver}${plain}"
    install_or_update_xray_core "install"

    if [ -f "$CONFIG_FILE" ]; then
        if xray run -test -c "$CONFIG_FILE"; then
            if systemctl restart xray && systemctl is-active --quiet xray; then
                new_ver=$(xray version 2>/dev/null | head -n 1 || echo "未知")
                echo -e "${green}[信息] Xray 内核更新完毕，当前版本：${new_ver}${plain}"
            else
                echo -e "${red}[错误] 内核更新后服务重启失败，最近日志如下：${plain}"
                journalctl -u xray -n 20 --no-pager
                exit 1
            fi
        else
            echo -e "${red}[警告] 新版内核配置兼容性校验失败，请检查 ${CONFIG_FILE}。${plain}"
            exit 1
        fi
    fi
}

# 4. 查看内核版本、运行状态与日志
show_status() {
    echo ""
    echo -e "${green}================= Xray 内核版本 =================${plain}"
    xray version 2>/dev/null | head -n 2 || echo "未检测到 Xray 内核"
    echo -e "${green}================= Xray 服务运行状态 =================${plain}"
    systemctl status xray --no-pager | head -n 12
    if command -v caddy >/dev/null 2>&1 || [ -f "$XRAY_CADDY_DROPIN" ]; then
        echo -e "${green}================= Caddy 运行与自启状态 ==============${plain}"
        local caddy_active caddy_enabled
        caddy_active=$(systemctl is-active caddy 2>/dev/null || echo "unknown")
        caddy_enabled=$(systemctl is-enabled caddy 2>/dev/null || echo "unknown")
        if [ "$caddy_active" = "active" ]; then
            echo -e " 运行状态 : ${green}${caddy_active}${plain}"
        else
            echo -e " 运行状态 : ${red}${caddy_active}${plain}"
        fi
        if [ "$caddy_enabled" = "enabled" ]; then
            echo -e " 开机自启 : ${green}${caddy_enabled}${plain}"
        else
            echo -e " 开机自启 : ${red}${caddy_enabled} (警告: 重启后可能导致 Reality 断连，建议执行 systemctl enable caddy)${plain}"
        fi
        systemctl status caddy --no-pager 2>/dev/null | head -n 8 || true
    fi
    echo -e "${green}================= 最近 15 条运行日志 ================${plain}"
    journalctl -u xray -n 15 --no-pager
    echo -e "${green}=====================================================${plain}"
    echo ""
}

# 5. 彻底卸载 Xray 及清理全部配置
uninstall_xray() {
    echo ""
    read -p "$(echo -e "${yellow}确定要彻底卸载 Xray、清理防火墙规则与全部配置吗？(y/N): ${plain}")" confirm
    if [[ "$confirm" =~ ^[Yy]$ ]]; then
        if [ -f "$CACHE_FILE" ]; then
            # shellcheck disable=SC1090
            source "$CACHE_FILE"
            [ -n "${XRAY_PORT:-}" ] && remove_port_firewall "$XRAY_PORT"
        fi
        configure_xray_caddy_ordering 0
        systemctl stop xray >/dev/null 2>&1 || true
        systemctl disable xray >/dev/null 2>&1 || true
        bash -c "$(curl -fsSL "$XRAY_INSTALL_URL")" @ remove >/dev/null 2>&1 || true
        rm -rf "$CONFIG_DIR" "$SUB_DIR"
        rm -f "$SYSCTL_FILE" "$SCRIPT_PATH"
        sysctl --system >/dev/null 2>&1 || true

        if command -v caddy >/dev/null 2>&1 && [ -f "$CADDY_FILE" ]; then
            if is_caddy_single_xmgr_site "$CADDY_FILE"; then
                read -p "检测到由 xmgr 托管的单站 Caddy 站点，是否同时停止并清理 Caddy 配置与站点目录？(y/N): " del_caddy
                if [[ "$del_caddy" =~ ^[Yy]$ ]]; then
                    systemctl stop caddy >/dev/null 2>&1 || true
                    systemctl disable caddy >/dev/null 2>&1 || true
                    rm -f "$CADDY_FILE"
                    rm -rf "$SITE_ROOT"
                else
                    local kept_dom=""
                    kept_dom=$(get_caddy_site_hosts "$CADDY_FILE" | head -n 1 || true)
                    if [ -n "$kept_dom" ]; then
                        local kept_mode="standard"
                        grep -q "Primary Port Takeover Mode" "$CADDY_FILE" 2>/dev/null && kept_mode="takeover"
                        write_caddyfile "$kept_dom" "$kept_mode" ""
                        reload_caddy_safe "" || true
                    fi
                fi
            elif grep -q '# >>> xmgr-sub begin' "$CADDY_FILE" 2>/dev/null; then
                upsert_caddy_sub_block "" "" "" >/dev/null 2>&1 || true
                echo -e "${green}[信息] 已从多站 Caddyfile 中移除 xmgr 订阅标记段，其他网站保持不变。${plain}"
            fi
        fi

        echo -e "${green}[信息] Xray 及相关配置已完全卸载。${plain}"
        exit 0
    else
        echo -e "${green}[信息] 已取消卸载操作。${plain}"
    fi
}

# ==========================================
# 命令解析与帮助信息
# ==========================================

show_help() {
    echo ""
    echo -e " Xray (VLESS + Reality) 命令行管理脚本"
    echo -e " 使用方法: ${green}xmgr${plain} [命令]"
    echo ""
    echo -e "   ${green}install${plain}   - 一键部署或重配节点 (自动检测站点/双栈链接/DNS测速)"
    echo -e "   ${green}site${plain}      - 部署或拉取更新 GitHub 托管的静态站点页面"
    echo -e "   ${green}dns${plain}       - 检测系统 DNS 与 Xray 出站 IPv4/IPv6 延迟并推荐切换"
    echo -e "   ${green}update${plain}    - 仅升级 Xray-core 内核 (保留现有密钥与链接)"
    echo -e "   ${green}link${plain}      - 查看当前节点参数、双栈链接与订阅地址"
    echo -e "   ${green}restart${plain}   - 重启 Xray 核心服务"
    echo -e "   ${green}status${plain}    - 查看内核版本、Xray/Caddy 服务与自启状态及日志"
    echo -e "   ${green}uninstall${plain} - 彻底卸载 Xray 并清理防火墙与残留配置"
    echo -e "   ${green}help${plain}      - 显示当前帮助信息"
    echo ""
}

case "${1:-}" in
    install)   install_xray ;;
    site)      setup_caddy_site "standalone" ;;
    dns)       check_and_optimize_dns "standalone" ;;
    update)    update_xray ;;
    link)      show_link ;;
    restart)
        systemctl restart xray && echo -e "${green}[信息] Xray 服务已重启完毕。${plain}"
        ;;
    status)    show_status ;;
    uninstall) uninstall_xray ;;
    *)         show_help ;;
esac
