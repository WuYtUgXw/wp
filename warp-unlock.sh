#!/usr/bin/env bash
# ==============================================================================
# WARP Unlock Manager (WireProxy Socks5 & WireGuard NIC + xboard-node Routing)
# 支持系统: Debian / Ubuntu / CentOS / Rocky / AlmaLinux / Fedora (amd64 / arm64)
# 功能:
#   1. WireProxy 本地 Socks5 代理模式 (推荐，不影响本机网络，配合 xboard-node 分流)
#   2. WireGuard 网卡接管模式 (支持 仅IPv6 / 仅IPv4 / 双栈，带防断连策略路由)
#   3. 内置流媒体与 AI 解锁检测 (ChatGPT / Claude / Gemini / Netflix / Disney+)
#   4. 自动生成 xboard-node (Xray / Sing-box 双内核) 分流配置片段
#   5. systemd 开机自启、状态监控、日志查看、更换账号/IP、完整卸载
# ==============================================================================

set -uo pipefail

# -------------------------- 常量与路径定义 ------------------------------------
readonly SCRIPT_VERSION="1.0.0"
readonly WORK_DIR="/etc/warp-unlock"
readonly SETTINGS_FILE="${WORK_DIR}/settings.env"
readonly WGCF_BIN="/usr/local/bin/wgcf"
readonly WIREPROXY_BIN="/usr/local/bin/wireproxy"
readonly SELF_BIN="/usr/local/bin/warp-unlock"
readonly WGCF_ACCOUNT="${WORK_DIR}/wgcf-account.toml"
readonly WGCF_PROFILE="${WORK_DIR}/wgcf-profile.conf"
readonly WIREPROXY_CONF="${WORK_DIR}/wireproxy.conf"
readonly WIREPROXY_SERVICE="warp-wireproxy"
readonly WIREPROXY_UNIT="/etc/systemd/system/${WIREPROXY_SERVICE}.service"
readonly WG_IFACE="warp"
readonly WG_CONF="/etc/wireguard/${WG_IFACE}.conf"
readonly WG_SERVICE="wg-quick@${WG_IFACE}"
readonly XBOARD_EXPORT_DIR="${WORK_DIR}/xboard-node"

# Fallback 版本（防止 GitHub API 限流时无法获取 latest）
readonly WGCF_FALLBACK_VER="2.2.25"
readonly WIREPROXY_FALLBACK_VER="1.0.9"

# 颜色定义
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly CYAN='\033[0;36m'
readonly BOLD='\033[1m'
readonly NC='\033[0m'

# 默认配置
SOCKS_PORT="40000"
WG_MODE=""
WARP_ENDPOINT=""

# -------------------------- 基础日志与工具函数 --------------------------------
log_info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

pause_menu() {
    echo ""
    read -rp "按回车键返回主菜单..." _
}

check_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        log_err "请使用 root 权限运行本脚本（例如: sudo bash $0）"
        exit 1
    fi
}

check_os_and_arch() {
    if [[ ! -f /etc/os-release ]]; then
        log_err "无法识别当前操作系统，本脚本仅支持主流 Linux 发行版。"
        exit 1
    fi

    if command -v apt-get >/dev/null 2>&1; then
        PKG_MGR="apt"
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
    elif command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
    else
        log_err "未找到支持的包管理器（apt / dnf / yum）。"
        exit 1
    fi

    case "$(uname -m)" in
        x86_64|amd64) ARCH="amd64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *)
            log_err "暂不支持当前 CPU 架构: $(uname -m)"
            exit 1
            ;;
    esac
}

load_settings() {
    mkdir -p "${WORK_DIR}"
    if [[ -f "${SETTINGS_FILE}" ]]; then
        # shellcheck disable=SC1090
        source "${SETTINGS_FILE}"
    fi
}

save_settings() {
    mkdir -p "${WORK_DIR}"
    cat > "${SETTINGS_FILE}" <<EOF
SOCKS_PORT="${SOCKS_PORT}"
WG_MODE="${WG_MODE}"
WARP_ENDPOINT="${WARP_ENDPOINT}"
EOF
    chmod 600 "${SETTINGS_FILE}"
}

install_self_shortcut() {
    local current_script
    current_script="$(readlink -f "$0" 2>/dev/null || echo "$0")"
    if [[ -f "${current_script}" && "${current_script}" != "${SELF_BIN}" ]]; then
        cp -f "${current_script}" "${SELF_BIN}"
        chmod +x "${SELF_BIN}"
    fi
}

install_base_deps() {
    local need_install=()
    for cmd in curl tar grep awk sed ip; do
        command -v "${cmd}" >/dev/null 2>&1 || need_install+=("${cmd}")
    done

    if [[ ${#need_install[@]} -eq 0 ]]; then
        return 0
    fi

    log_info "正在安装基础依赖..."
    case "${PKG_MGR}" in
        apt)
            apt-get update -y >/dev/null 2>&1
            apt-get install -y curl ca-certificates tar iproute2 gnupg >/dev/null 2>&1
            ;;
        dnf|yum)
            ${PKG_MGR} install -y curl ca-certificates tar iproute >/dev/null 2>&1
            ;;
    esac
}

detect_host_network() {
    HOST_V4=""
    HOST_V6=""
    LOCAL_V4=""
    LOCAL_V6=""

    HOST_V4="$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    HOST_V6="$(curl -6 -fsSL --max-time 5 https://api6.ipify.org 2>/dev/null || true)"
    LOCAL_V4="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)"
    LOCAL_V6="$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)"

    if [[ -n "${HOST_V4}" ]]; then
        WARP_ENDPOINT="162.159.192.1:2408"
    elif [[ -n "${HOST_V6}" ]]; then
        WARP_ENDPOINT="[2606:4700:d0::a29f:c001]:2408"
    else
        WARP_ENDPOINT="engage.cloudflareclient.com:2408"
    fi
}

# -------------------------- 二进制下载与账号注册 ------------------------------
get_github_latest_tag() {
    local repo="$1"
    local fallback="$2"
    local tag
    tag="$(curl -fsSL --max-time 10 "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
        | grep -m1 '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/' || true)"
    if [[ -n "${tag}" ]]; then
        echo "${tag}"
    else
        echo "${fallback}"
    fi
}

install_wgcf() {
    if [[ -x "${WGCF_BIN}" ]]; then
        return 0
    fi
    local ver url
    ver="$(get_github_latest_tag "ViRb3/wgcf" "${WGCF_FALLBACK_VER}")"
    url="https://github.com/ViRb3/wgcf/releases/download/v${ver}/wgcf_${ver}_linux_${ARCH}"
    log_info "正在下载 wgcf v${ver} (${ARCH})..."
    if ! curl -fsSL --retry 3 --max-time 60 -o "${WGCF_BIN}" "${url}"; then
        log_err "下载 wgcf 失败: ${url}"
        return 1
    fi
    chmod +x "${WGCF_BIN}"
    log_ok "wgcf 安装完成"
}

install_wireproxy() {
    if [[ -x "${WIREPROXY_BIN}" ]]; then
        return 0
    fi
    local ver url tmp_dir bin_found
    ver="$(get_github_latest_tag "windtf/wireproxy" "${WIREPROXY_FALLBACK_VER}")"
    url="https://github.com/windtf/wireproxy/releases/download/v${ver}/wireproxy_linux_${ARCH}.tar.gz"
    tmp_dir="$(mktemp -d)"
    log_info "正在下载 wireproxy v${ver} (${ARCH})..."
    if ! curl -fsSL --retry 3 --max-time 60 -o "${tmp_dir}/wireproxy.tar.gz" "${url}"; then
        rm -rf "${tmp_dir}"
        log_err "下载 wireproxy 失败: ${url}"
        return 1
    fi
    tar -xzf "${tmp_dir}/wireproxy.tar.gz" -C "${tmp_dir}"
    bin_found="$(find "${tmp_dir}" -type f -name "wireproxy" | head -n1)"
    if [[ -z "${bin_found}" ]]; then
        rm -rf "${tmp_dir}"
        log_err "解压 wireproxy 失败，未找到可执行文件"
        return 1
    fi
    mv -f "${bin_found}" "${WIREPROXY_BIN}"
    chmod +x "${WIREPROXY_BIN}"
    rm -rf "${tmp_dir}"
    log_ok "wireproxy 安装完成"
}

ensure_wgcf_profile() {
    local force_recreate="${1:-false}"
    mkdir -p "${WORK_DIR}"
    install_wgcf || return 1

    if [[ "${force_recreate}" == "true" ]]; then
        rm -f "${WGCF_ACCOUNT}" "${WGCF_PROFILE}"
    fi

    pushd "${WORK_DIR}" >/dev/null || return 1
    if [[ ! -f "${WGCF_ACCOUNT}" ]]; then
        log_info "正在向 Cloudflare 注册新的 WARP 账号..."
        if ! "${WGCF_BIN}" register --accept-tos >/dev/null 2>&1; then
            popd >/dev/null || true
            log_err "注册 WARP 账号失败，请检查服务器网络是否能连通 Cloudflare API。"
            return 1
        fi
        log_ok "WARP 账号注册成功"
    fi

    if [[ ! -f "${WGCF_PROFILE}" ]]; then
        log_info "正在生成 WireGuard 配置文件..."
        if ! "${WGCF_BIN}" generate >/dev/null 2>&1; then
            popd >/dev/null || true
            log_err "生成 wgcf-profile.conf 失败。"
            return 1
        fi
        chmod 600 "${WGCF_ACCOUNT}" "${WGCF_PROFILE}"
        log_ok "WireGuard 配置已生成: ${WGCF_PROFILE}"
    fi
    popd >/dev/null || true
}

extract_wgcf_fields() {
    WG_PRIV_KEY="$(grep -E '^PrivateKey' "${WGCF_PROFILE}" | head -n1 | cut -d'=' -f2- | xargs)"
    WG_PUB_KEY="$(grep -E '^PublicKey' "${WGCF_PROFILE}" | head -n1 | cut -d'=' -f2- | xargs)"
    WG_ADDR_V4="$(grep -E '^Address' "${WGCF_PROFILE}" | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]+' | head -n1)"
    WG_ADDR_V6="$(grep -E '^Address' "${WGCF_PROFILE}" | grep -Eo '[0-9a-fA-F:]+/[0-9]+' | grep ':' | head -n1)"
    if [[ -z "${WG_PRIV_KEY}" || -z "${WG_PUB_KEY}" || -z "${WG_ADDR_V4}" ]]; then
        log_err "解析 ${WGCF_PROFILE} 失败，关键字段缺失。"
        return 1
    fi
}

# -------------------------- 模式 1: WireProxy Socks5 --------------------------
build_wireproxy_config() {
    extract_wgcf_fields || return 1
    detect_host_network

    local addr_line="${WG_ADDR_V4}"
    [[ -n "${WG_ADDR_V6}" ]] && addr_line="${WG_ADDR_V4}, ${WG_ADDR_V6}"

    cat > "${WIREPROXY_CONF}" <<EOF
[Interface]
PrivateKey = ${WG_PRIV_KEY}
Address = ${addr_line}
DNS = 1.1.1.1, 2606:4700:4700::1111
MTU = 1280

[Peer]
PublicKey = ${WG_PUB_KEY}
Endpoint = ${WARP_ENDPOINT}
AllowedIPs = 0.0.0.0/0, ::/0
KeepAlive = 25

[Socks5]
BindAddress = 127.0.0.1:${SOCKS_PORT}
EOF
    chmod 600 "${WIREPROXY_CONF}"
}

install_wireproxy_service() {
    cat > "${WIREPROXY_UNIT}" <<EOF
[Unit]
Description=Cloudflare WARP WireProxy SOCKS5 Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${WIREPROXY_BIN} -c ${WIREPROXY_CONF}
Restart=on-failure
RestartSec=3s
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "${WIREPROXY_SERVICE}" >/dev/null 2>&1
    systemctl restart "${WIREPROXY_SERVICE}"
}

setup_wireproxy_mode() {
    echo ""
    echo -e "${BOLD}=== 安装 WireProxy 本地 Socks5 模式（推荐配合 xboard-node） ===${NC}"
    read -rp "请输入本地 Socks5 监听端口 [默认 ${SOCKS_PORT}]: " input_port
    if [[ -n "${input_port}" ]]; then
        if [[ ! "${input_port}" =~ ^[0-9]+$ ]] || (( input_port < 1024 || input_port > 65535 )); then
            log_err "无效端口号，请输入 1024-65535 之间的数字。"
            return 1
        fi
        SOCKS_PORT="${input_port}"
    fi

    install_base_deps
    install_wireproxy || return 1
    ensure_wgcf_profile false || return 1
    build_wireproxy_config || return 1
    install_wireproxy_service
    save_settings

    sleep 2
    if systemctl is-active --quiet "${WIREPROXY_SERVICE}"; then
        log_ok "WireProxy 已启动并设为开机自启，监听地址: 127.0.0.1:${SOCKS_PORT}"
        local trace warp_stat warp_ip
        trace="$(curl -fsSL --max-time 8 -x "socks5h://127.0.0.1:${SOCKS_PORT}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
        warp_stat="$(echo "${trace}" | awk -F= '$1=="warp"{print $2}')"
        warp_ip="$(echo "${trace}" | awk -F= '$1=="ip"{print $2}')"
        if [[ "${warp_stat}" == "on" || "${warp_stat}" == "plus" ]]; then
            log_ok "WARP 隧道连通正常！(warp=${warp_stat}, 出口 IP: ${warp_ip})"
        else
            log_warn "WireProxy 进程已运行，但首次连通测试暂未返回 warp=on，请稍后使用检测菜单验证。"
        fi
        generate_xboard_configs >/dev/null 2>&1
        echo -e "${GREEN}已同步导出 xboard-node 分流配置到:${NC} ${XBOARD_EXPORT_DIR}"
        echo -e "你可以在主菜单选 ${BOLD}[3]${NC} 直接查看并复制配置。"
    else
        log_err "WireProxy 启动失败，请查看日志: journalctl -u ${WIREPROXY_SERVICE} -n 30 --no-pager"
        return 1
    fi
}

# -------------------------- 模式 2: WireGuard 网卡模式 -------------------------
install_wireguard_tools() {
    if command -v wg >/dev/null 2>&1 && command -v wg-quick >/dev/null 2>&1; then
        return 0
    fi
    log_info "正在安装 WireGuard 工具包..."
    case "${PKG_MGR}" in
        apt)
            apt-get update -y >/dev/null 2>&1
            apt-get install -y wireguard-tools iproute2 >/dev/null 2>&1
            ;;
        dnf|yum)
            ${PKG_MGR} install -y epel-release >/dev/null 2>&1 || true
            ${PKG_MGR} install -y wireguard-tools iproute >/dev/null 2>&1
            ;;
    esac

    if ! command -v wg-quick >/dev/null 2>&1; then
        log_err "wireguard-tools 安装失败。"
        return 1
    fi
}

check_wireguard_kernel() {
    if modprobe wireguard 2>/dev/null || [[ -d /sys/module/wireguard ]]; then
        return 0
    fi
    if command -v wireguard-go >/dev/null 2>&1 || command -v boringtun >/dev/null 2>&1; then
        return 0
    fi
    log_warn "当前系统内核未检测到原生 wireguard 模块（常见于 OpenVZ/LXC 容器）。"
    log_warn "建议改用 [1] WireProxy 本地 Socks5 模式（纯用户态，无需内核模块）。"
    read -rp "是否仍尝试继续？[y/N]: " ans
    [[ "${ans,,}" == "y" ]]
}

build_wireguard_nic_config() {
    local mode="$1"
    extract_wgcf_fields || return 1
    detect_host_network

    mkdir -p /etc/wireguard
    local allowed_ips=""
    local post_up=""
    local post_down=""

    case "${mode}" in
        ipv6)
            allowed_ips="::/0"
            if [[ -n "${LOCAL_V6}" ]]; then
                post_up="PostUp = ip -6 rule add from ${LOCAL_V6} lookup main"
                post_down="PostDown = ip -6 rule delete from ${LOCAL_V6} lookup main"
            fi
            ;;
        ipv4)
            allowed_ips="0.0.0.0/0"
            if [[ -n "${LOCAL_V4}" ]]; then
                post_up="PostUp = ip -4 rule add from ${LOCAL_V4} lookup main"
                post_down="PostDown = ip -4 rule delete from ${LOCAL_V4} lookup main"
            fi
            ;;
        dual)
            allowed_ips="0.0.0.0/0, ::/0"
            if [[ -n "${LOCAL_V4}" ]]; then
                post_up+="PostUp = ip -4 rule add from ${LOCAL_V4} lookup main"$'\n'
                post_down+="PostDown = ip -4 rule delete from ${LOCAL_V4} lookup main"$'\n'
            fi
            if [[ -n "${LOCAL_V6}" ]]; then
                post_up+="PostUp = ip -6 rule add from ${LOCAL_V6} lookup main"
                post_down+="PostDown = ip -6 rule delete from ${LOCAL_V6} lookup main"
            fi
            ;;
        *)
            log_err "未知网卡模式: ${mode}"
            return 1
            ;;
    esac

    # 仅在系统具备 resolvconf 时写 DNS，避免最小化系统 wg-quick 启动报错
    local dns_line=""
    if command -v resolvconf >/dev/null 2>&1; then
        dns_line="DNS = 1.1.1.1, 2606:4700:4700::1111"
    fi

    local addr_line="${WG_ADDR_V4}"
    [[ -n "${WG_ADDR_V6}" ]] && addr_line="${WG_ADDR_V4}, ${WG_ADDR_V6}"

    {
        echo "[Interface]"
        echo "PrivateKey = ${WG_PRIV_KEY}"
        echo "Address = ${addr_line}"
        echo "MTU = 1280"
        [[ -n "${dns_line}" ]] && echo "${dns_line}"
        [[ -n "${post_up}" ]] && printf '%s\n' "${post_up}"
        [[ -n "${post_down}" ]] && printf '%s\n' "${post_down}"
        echo ""
        echo "[Peer]"
        echo "PublicKey = ${WG_PUB_KEY}"
        echo "AllowedIPs = ${allowed_ips}"
        echo "Endpoint = ${WARP_ENDPOINT}"
        echo "PersistentKeepalive = 25"
    } > "${WG_CONF}"
    chmod 600 "${WG_CONF}"
}

setup_wireguard_mode() {
    echo ""
    echo -e "${BOLD}=== 安装 WireGuard 网卡模式 ===${NC}"
    echo "  1) 仅接管 IPv6 出口（最安全，适合给纯 IPv4 VPS 增加 WARP IPv6 解锁 AI）"
    echo "  2) 仅接管 IPv4 出口（自动写入本机防断连策略路由）"
    echo "  3) 双栈接管 IPv4 + IPv6（自动写入本机防断连策略路由）"
    echo "  0) 取消返回"
    read -rp "请选择接管模式 [1-3]: " mode_choice

    local selected_mode=""
    case "${mode_choice}" in
        1) selected_mode="ipv6" ;;
        2) selected_mode="ipv4" ;;
        3) selected_mode="dual" ;;
        0) return 0 ;;
        *) log_err "无效选择"; return 1 ;;
    esac

    install_base_deps
    install_wireguard_tools || return 1
    check_wireguard_kernel || return 1
    ensure_wgcf_profile false || return 1

    # 如果网卡已运行，先停止避免规则残留
    if systemctl is-active --quiet "${WG_SERVICE}" 2>/dev/null; then
        systemctl stop "${WG_SERVICE}" >/dev/null 2>&1 || true
    fi

    build_wireguard_nic_config "${selected_mode}" || return 1
    WG_MODE="${selected_mode}"
    save_settings

    systemctl daemon-reload
    systemctl enable "${WG_SERVICE}" >/dev/null 2>&1
    if systemctl start "${WG_SERVICE}"; then
        log_ok "WireGuard 网卡 (${WG_IFACE}) 已启动并设为开机自启，模式: ${selected_mode}"
        sleep 2
        show_quick_warp_trace
    else
        log_err "启动 ${WG_SERVICE} 失败！请检查: journalctl -u ${WG_SERVICE} -n 30 --no-pager"
        return 1
    fi
}

# -------------------------- xboard-node 分流配置生成 --------------------------
generate_xboard_configs() {
    mkdir -p "${XBOARD_EXPORT_DIR}"

    # 1. Xray 内核：Custom Outbounds (WireProxy Socks5)
    cat > "${XBOARD_EXPORT_DIR}/xray-custom-outbounds.json" <<EOF
[
  {
    "tag": "warp-socks5",
    "protocol": "socks",
    "settings": {
      "servers": [
        {
          "address": "127.0.0.1",
          "port": ${SOCKS_PORT}
        }
      ]
    }
  }
]
EOF

    # 2. Xray 内核：Custom Routes (流媒体 + AI)
    cat > "${XBOARD_EXPORT_DIR}/xray-custom-routes.json" <<'EOF'
[
  {
    "type": "field",
    "outboundTag": "warp-socks5",
    "domain": [
      "domain:openai.com",
      "domain:chatgpt.com",
      "domain:oaistatic.com",
      "domain:oaiusercontent.com",
      "domain:sora.com",
      "domain:anthropic.com",
      "domain:claude.ai",
      "domain:claude.com",
      "domain:gemini.google.com",
      "domain:generativelanguage.googleapis.com",
      "domain:aistudio.google.com",
      "domain:ai.google.dev",
      "domain:notebooklm.google.com",
      "domain:perplexity.ai",
      "domain:grok.com",
      "domain:x.ai",
      "domain:copilot.microsoft.com",
      "domain:netflix.com",
      "domain:netflix.net",
      "domain:nflxvideo.net",
      "domain:nflximg.net",
      "domain:nflxso.net",
      "domain:nflxext.com",
      "domain:disneyplus.com",
      "domain:disney-plus.net",
      "domain:bamgrid.com",
      "domain:dssott.com",
      "domain:hulu.com",
      "domain:max.com",
      "domain:hbomax.com",
      "domain:primevideo.com",
      "domain:tiktok.com",
      "domain:tiktokv.com",
      "domain:tiktokcdn.com"
    ]
  }
]
EOF

    # 3. Sing-box 内核：Custom Outbounds (WireProxy Socks5)
    cat > "${XBOARD_EXPORT_DIR}/singbox-custom-outbounds.json" <<EOF
[
  {
    "type": "socks",
    "tag": "warp-socks5",
    "server": "127.0.0.1",
    "server_port": ${SOCKS_PORT},
    "version": "5"
  }
]
EOF

    # 4. Sing-box 内核：Custom Routes (流媒体 + AI)
    cat > "${XBOARD_EXPORT_DIR}/singbox-custom-routes.json" <<'EOF'
[
  {
    "domain_suffix": [
      "openai.com",
      "chatgpt.com",
      "oaistatic.com",
      "oaiusercontent.com",
      "sora.com",
      "anthropic.com",
      "claude.ai",
      "claude.com",
      "gemini.google.com",
      "generativelanguage.googleapis.com",
      "aistudio.google.com",
      "ai.google.dev",
      "notebooklm.google.com",
      "perplexity.ai",
      "grok.com",
      "x.ai",
      "copilot.microsoft.com",
      "netflix.com",
      "netflix.net",
      "nflxvideo.net",
      "nflximg.net",
      "nflxso.net",
      "nflxext.com",
      "disneyplus.com",
      "disney-plus.net",
      "bamgrid.com",
      "dssott.com",
      "hulu.com",
      "max.com",
      "hbomax.com",
      "primevideo.com",
      "tiktok.com",
      "tiktokv.com",
      "tiktokcdn.com"
    ],
    "outbound": "warp-socks5"
  }
]
EOF

    # 5. WireGuard 仅 IPv6 网卡模式时的出站示例（Xray & Sing-box）
    cat > "${XBOARD_EXPORT_DIR}/nic-ipv6-outbound-reference.json" <<'EOF'
{
  "xray_ipv6_outbound": {
    "tag": "warp-ipv6",
    "protocol": "freedom",
    "settings": {
      "domainStrategy": "UseIPv6"
    }
  },
  "singbox_ipv6_outbound": {
    "type": "direct",
    "tag": "warp-ipv6",
    "domain_strategy": "ipv6_only"
  }
}
EOF
}

show_xboard_config_menu() {
    generate_xboard_configs
    echo ""
    echo -e "${BOLD}=== xboard-node 流媒体 & AI 分流配置 ===${NC}"
    echo -e "当前 WARP Socks5 地址: ${GREEN}127.0.0.1:${SOCKS_PORT}${NC}"
    echo -e "配置文件已全部保存到: ${CYAN}${XBOARD_EXPORT_DIR}${NC}"
    echo ""
    echo "请选择你 xboard-node 使用的内核类型："
    echo "  1) Sing-box 内核（xboard-node 默认推荐）"
    echo "  2) Xray-core 内核"
    echo "  3) WireGuard 仅 IPv6 网卡模式出站参考"
    echo "  0) 返回"
    read -rp "请选择 [0-3]: " k_choice

    case "${k_choice}" in
        1)
            echo ""
            echo -e "${YELLOW}--- [Sing-box] Custom Outbounds（复制到 Xboard 面板自定义出站）---${NC}"
            cat "${XBOARD_EXPORT_DIR}/singbox-custom-outbounds.json"
            echo ""
            echo -e "${YELLOW}--- [Sing-box] Custom Routes（复制到 Xboard 面板自定义路由）---${NC}"
            cat "${XBOARD_EXPORT_DIR}/singbox-custom-routes.json"
            ;;
        2)
            echo ""
            echo -e "${YELLOW}--- [Xray] Custom Outbounds（复制到 Xboard 面板自定义出站）---${NC}"
            cat "${XBOARD_EXPORT_DIR}/xray-custom-outbounds.json"
            echo ""
            echo -e "${YELLOW}--- [Xray] Custom Routes（复制到 Xboard 面板自定义路由）---${NC}"
            cat "${XBOARD_EXPORT_DIR}/xray-custom-routes.json"
            ;;
        3)
            echo ""
            echo -e "${YELLOW}--- WireGuard 仅 IPv6 网卡模式出站参考（路由 outbound 改为 warp-ipv6）---${NC}"
            cat "${XBOARD_EXPORT_DIR}/nic-ipv6-outbound-reference.json"
            ;;
        0) return 0 ;;
        *) log_err "无效选项" ;;
    esac
}

# -------------------------- 流媒体与 AI 解锁检测 ------------------------------
run_unlock_check_target() {
    local label="$1"
    shift
    local extra_args=("$@")

    echo ""
    echo -e "${BOLD}${BLUE}>>> 正在检测通道: ${label}${NC}"

    # 1. Cloudflare Trace (WARP 状态 / IP / 国家)
    local trace warp_st ip_addr loc
    trace="$(curl -fsSL --max-time 8 "${extra_args[@]}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
    if [[ -z "${trace}" ]]; then
        echo -e "  连接状态 : ${RED}无法连通出口网络${NC}"
        return 1
    fi
    warp_st="$(echo "${trace}" | awk -F= '$1=="warp"{print $2}')"
    ip_addr="$(echo "${trace}" | awk -F= '$1=="ip"{print $2}')"
    loc="$(echo "${trace}" | awk -F= '$1=="loc"{print $2}')"
    echo -e "  出口信息 : IP=${CYAN}${ip_addr}${NC}  地区=${CYAN}${loc}${NC}  WARP=${GREEN}${warp_st}${NC}"

    # 2. ChatGPT / OpenAI 检测
    local oai_web oai_api
    oai_web="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "${extra_args[@]}" \
        -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" \
        "https://chatgpt.com/cdn-cgi/trace" 2>/dev/null || echo "000")"
    oai_api="$(curl -s --max-time 8 "${extra_args[@]}" "https://api.openai.com/v1/models" 2>/dev/null || true)"
    if echo "${oai_api}" | grep -qi "unsupported_country_region_territory"; then
        echo -e "  ChatGPT  : ${RED}未解锁（地区不支持）${NC}"
    elif echo "${oai_api}" | grep -qiE "invalid_request_error|missing_bearer|You didn't provide an API key"; then
        if [[ "${oai_web}" == "200" ]]; then
            echo -e "  ChatGPT  : ${GREEN}已解锁（API + Web 可达）${NC}"
        else
            echo -e "  ChatGPT  : ${YELLOW}API 可用，Web 端可能触发人机验证 (HTTP ${oai_web})${NC}"
        fi
    else
        echo -e "  ChatGPT  : ${YELLOW}状态未知或被风控拦截 (Web HTTP ${oai_web})${NC}"
    fi

    # 3. Claude (Anthropic) 检测
    local claude_code claude_hdr
    claude_hdr="$(curl -sI --max-time 8 "${extra_args[@]}" \
        -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" \
        "https://claude.ai/login" 2>/dev/null || true)"
    claude_code="$(echo "${claude_hdr}" | awk 'NR==1{print $2}')"
    if echo "${claude_hdr}" | grep -qi "unavailable"; then
        echo -e "  Claude   : ${RED}未解锁（地区不支持）${NC}"
    elif [[ "${claude_code}" == "200" || "${claude_code}" == "302" || "${claude_code}" == "307" ]]; then
        echo -e "  Claude   : ${GREEN}已解锁 (HTTP ${claude_code})${NC}"
    elif [[ "${claude_code}" == "403" ]]; then
        echo -e "  Claude   : ${YELLOW}触发 Cloudflare 盾/风控 (HTTP 403)${NC}"
    else
        echo -e "  Claude   : ${RED}访问异常 (HTTP ${claude_code:-000})${NC}"
    fi

    # 4. Google Gemini 检测
    local gem_body
    gem_body="$(curl -sL --max-time 8 "${extra_args[@]}" \
        -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" \
        "https://gemini.google.com" 2>/dev/null || true)"
    if echo "${gem_body}" | grep -q "45631641,null,true"; then
        echo -e "  Gemini   : ${GREEN}已解锁${NC}"
    elif echo "${gem_body}" | grep -qi "gemini.google.com/faq\|not available in your country"; then
        echo -e "  Gemini   : ${RED}未解锁（地区受限）${NC}"
    elif [[ -n "${gem_body}" ]]; then
        echo -e "  Gemini   : ${YELLOW}页面可达（未命中明确地区标记，建议浏览器实测）${NC}"
    else
        echo -e "  Gemini   : ${RED}连接超时或失败${NC}"
    fi

    # 5. Netflix 检测 (非自制剧 81280792 + 自制剧 80018499)
    local nf_full nf_orig
    nf_full="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "${extra_args[@]}" \
        -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" \
        "https://www.netflix.com/title/81280792" 2>/dev/null || echo "000")"
    nf_orig="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "${extra_args[@]}" \
        -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" \
        "https://www.netflix.com/title/80018499" 2>/dev/null || echo "000")"
    if [[ "${nf_full}" == "200" ]]; then
        echo -e "  Netflix  : ${GREEN}完整解锁（非自制剧 + 自制剧）${NC}"
    elif [[ "${nf_orig}" == "200" ]]; then
        echo -e "  Netflix  : ${YELLOW}仅解锁自制剧 (Originals Only)${NC}"
    elif [[ "${nf_full}" == "403" || "${nf_orig}" == "403" ]]; then
        echo -e "  Netflix  : ${RED}未解锁（IP 被封锁 / 403）${NC}"
    else
        echo -e "  Netflix  : ${RED}未解锁或异常 (Full:${nf_full} / Orig:${nf_orig})${NC}"
    fi

    # 6. Disney+ 检测
    local dp_code dp_loc
    dp_loc="$(curl -sI --max-time 8 "${extra_args[@]}" \
        -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" \
        "https://www.disneyplus.com/" 2>/dev/null || true)"
    dp_code="$(echo "${dp_loc}" | awk 'NR==1{print $2}')"
    if echo "${dp_loc}" | grep -qi "unavailable"; then
        echo -e "  Disney+  : ${RED}未解锁（地区不可用）${NC}"
    elif [[ "${dp_code}" == "200" || "${dp_code}" == "301" || "${dp_code}" == "302" || "${dp_code}" == "307" ]]; then
        echo -e "  Disney+  : ${GREEN}可达 / 支持地区 (HTTP ${dp_code})${NC}"
    else
        echo -e "  Disney+  : ${RED}未解锁或受限 (HTTP ${dp_code:-000})${NC}"
    fi
}

unlock_check_menu() {
    echo ""
    echo -e "${BOLD}=== 流媒体 & AI 解锁检测 ===${NC}"
    echo "  1) 自动检测当前已启用的 WARP 通道与本机出口"
    echo "  2) 仅检测 WireProxy Socks5 (127.0.0.1:${SOCKS_PORT})"
    echo "  3) 仅检测本机直连 / WireGuard 网卡 (IPv4 & IPv6)"
    echo "  4) 调用社区完整检测脚本 (check.unlock.media)"
    echo "  0) 返回"
    read -rp "请选择 [0-4]: " c_choice

    case "${c_choice}" in
        1)
            if systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
                run_unlock_check_target "WireProxy Socks5 (127.0.0.1:${SOCKS_PORT})" -x "socks5h://127.0.0.1:${SOCKS_PORT}"
            fi
            run_unlock_check_target "本机/网卡 IPv4 出口" -4
            run_unlock_check_target "本机/网卡 IPv6 出口" -6
            ;;
        2)
            if ! systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
                log_warn "WireProxy 服务当前未运行。"
                return 1
            fi
            run_unlock_check_target "WireProxy Socks5 (127.0.0.1:${SOCKS_PORT})" -x "socks5h://127.0.0.1:${SOCKS_PORT}"
            ;;
        3)
            run_unlock_check_target "本机/网卡 IPv4 出口" -4
            run_unlock_check_target "本机/网卡 IPv6 出口" -6
            ;;
        4)
            log_info "正在运行 RegionRestrictionCheck..."
            bash <(curl -L -s check.unlock.media)
            ;;
        0) return 0 ;;
        *) log_err "无效选择" ;;
    esac
}

# -------------------------- 服务与账号管理 ------------------------------------
show_quick_warp_trace() {
    local t4 t6
    t4="$(curl -4 -fsSL --max-time 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
    t6="$(curl -6 -fsSL --max-time 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
    if [[ -n "${t4}" ]]; then
        echo -e "  IPv4: $(echo "${t4}" | awk -F= '$1=="ip"{print $2}') (warp=$(echo "${t4}" | awk -F= '$1=="warp"{print $2}'), loc=$(echo "${t4}" | awk -F= '$1=="loc"{print $2}'))"
    fi
    if [[ -n "${t6}" ]]; then
        echo -e "  IPv6: $(echo "${t6}" | awk -F= '$1=="ip"{print $2}') (warp=$(echo "${t6}" | awk -F= '$1=="warp"{print $2}'), loc=$(echo "${t6}" | awk -F= '$1=="loc"{print $2}'))"
    fi
}

service_manage_menu() {
    echo ""
    echo -e "${BOLD}=== systemd 服务与状态管理 ===${NC}"
    echo "  1) 启动 / 重启 WireProxy 服务"
    echo "  2) 停止 WireProxy 服务"
    echo "  3) 查看 WireProxy 状态与最近日志"
    echo "  4) 启动 / 重启 WireGuard 网卡 (${WG_IFACE})"
    echo "  5) 停止 WireGuard 网卡 (${WG_IFACE})"
    echo "  6) 查看 WireGuard 状态与接口信息"
    echo "  0) 返回"
    read -rp "请选择 [0-6]: " s_choice

    case "${s_choice}" in
        1)
            [[ -f "${WIREPROXY_UNIT}" ]] || { log_err "尚未安装 WireProxy 服务"; return 1; }
            systemctl restart "${WIREPROXY_SERVICE}" && log_ok "WireProxy 已重启"
            ;;
        2)
            systemctl stop "${WIREPROXY_SERVICE}" 2>/dev/null && log_ok "WireProxy 已停止"
            ;;
        3)
            systemctl status "${WIREPROXY_SERVICE}" --no-pager || true
            echo ""
            journalctl -u "${WIREPROXY_SERVICE}" -n 20 --no-pager || true
            ;;
        4)
            [[ -f "${WG_CONF}" ]] || { log_err "尚未安装 WireGuard 网卡配置"; return 1; }
            systemctl restart "${WG_SERVICE}" && log_ok "WireGuard (${WG_IFACE}) 已重启"
            ;;
        5)
            systemctl stop "${WG_SERVICE}" 2>/dev/null && log_ok "WireGuard (${WG_IFACE}) 已停止"
            ;;
        6)
            systemctl status "${WG_SERVICE}" --no-pager || true
            echo ""
            wg show "${WG_IFACE}" 2>/dev/null || true
            ;;
        0) return 0 ;;
        *) log_err "无效选择" ;;
    esac
}

refresh_account_or_ip() {
    echo ""
    echo -e "${BOLD}=== 刷新 WARP 账号 / 更换出口 IP / 绑定 WARP+ ===${NC}"
    echo "  1) 仅重启服务刷新出口连接（保留当前账号）"
    echo "  2) 重新注册全新 WARP 免费账号并重载配置"
    echo "  3) 绑定已有 WARP+ License Key"
    echo "  0) 返回"
    read -rp "请选择 [0-3]: " r_choice

    case "${r_choice}" in
        1)
            systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null && systemctl restart "${WIREPROXY_SERVICE}"
            systemctl is-active --quiet "${WG_SERVICE}" 2>/dev/null && systemctl restart "${WG_SERVICE}"
            log_ok "已重启 WARP 服务。"
            ;;
        2)
            ensure_wgcf_profile true || return 1
            if [[ -f "${WIREPROXY_CONF}" ]]; then
                build_wireproxy_config && systemctl restart "${WIREPROXY_SERVICE}" 2>/dev/null || true
            fi
            if [[ -f "${WG_CONF}" && -n "${WG_MODE}" ]]; then
                build_wireguard_nic_config "${WG_MODE}" && systemctl restart "${WG_SERVICE}" 2>/dev/null || true
            fi
            log_ok "新账号注册并重载完成。"
            ;;
        3)
            ensure_wgcf_profile false || return 1
            read -rp "请输入你的 WARP+ License Key: " license_key
            [[ -z "${license_key}" ]] && { log_warn "未输入 Key，已取消"; return 0; }
            sed -i "s/^license_key = .*/license_key = '${license_key}'/" "${WGCF_ACCOUNT}"
            pushd "${WORK_DIR}" >/dev/null || return 1
            if "${WGCF_BIN}" update && "${WGCF_BIN}" generate; then
                popd >/dev/null || true
                if [[ -f "${WIREPROXY_CONF}" ]]; then
                    build_wireproxy_config && systemctl restart "${WIREPROXY_SERVICE}" 2>/dev/null || true
                fi
                if [[ -f "${WG_CONF}" && -n "${WG_MODE}" ]]; then
                    build_wireguard_nic_config "${WG_MODE}" && systemctl restart "${WG_SERVICE}" 2>/dev/null || true
                fi
                log_ok "WARP+ Key 绑定并重载成功！"
            else
                popd >/dev/null || true
                log_err "绑定 WARP+ Key 失败，请确认 Key 有效且未超设备数上限。"
            fi
            ;;
        0) return 0 ;;
        *) log_err "无效选择" ;;
    esac
}

uninstall_all() {
    echo ""
    log_warn "即将卸载所有 WARP 服务（WireProxy 与 WireGuard 网卡）、配置文件和快捷命令。"
    read -rp "确认完全卸载？[y/N]: " confirm
    [[ "${confirm,,}" != "y" ]] && { log_info "已取消卸载。"; return 0; }

    if systemctl list-unit-files | grep -q "^${WIREPROXY_SERVICE}.service"; then
        systemctl stop "${WIREPROXY_SERVICE}" 2>/dev/null || true
        systemctl disable "${WIREPROXY_SERVICE}" 2>/dev/null || true
    fi
    rm -f "${WIREPROXY_UNIT}"

    if [[ -f "${WG_CONF}" ]]; then
        systemctl stop "${WG_SERVICE}" 2>/dev/null || true
        systemctl disable "${WG_SERVICE}" 2>/dev/null || true
        rm -f "${WG_CONF}"
    fi

    systemctl daemon-reload
    rm -rf "${WORK_DIR}"
    rm -f "${WGCF_BIN}" "${WIREPROXY_BIN}" "${SELF_BIN}"

    log_ok "已完整卸载 WARP 解锁管理脚本及相关服务。"
    exit 0
}

# -------------------------- 状态面板与主菜单 ----------------------------------
show_status_header() {
    local wp_status wg_status
    if systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
        wp_status="${GREEN}运行中${NC} (127.0.0.1:${SOCKS_PORT})"
    elif [[ -f "${WIREPROXY_UNIT}" ]]; then
        wp_status="${YELLOW}已停止${NC}"
    else
        wp_status="${RED}未安装${NC}"
    fi

    if systemctl is-active --quiet "${WG_SERVICE}" 2>/dev/null; then
        wg_status="${GREEN}运行中${NC} (网卡: ${WG_IFACE}, 模式: ${WG_MODE:-unknown})"
    elif [[ -f "${WG_CONF}" ]]; then
        wg_status="${YELLOW}已停止${NC}"
    else
        wg_status="${RED}未安装${NC}"
    fi

    clear 2>/dev/null || true
    echo -e "${CYAN}================================================================${NC}"
    echo -e "${BOLD}   WARP 流媒体 & AI 解锁一键管理脚本 v${SCRIPT_VERSION} (适配 xboard-node)${NC}"
    echo -e "${CYAN}================================================================${NC}"
    echo -e "  WireProxy Socks5 : ${wp_status}"
    echo -e "  WireGuard 网卡   : ${wg_status}"
    echo -e "  快捷启动命令     : ${BOLD}warp-unlock${NC}"
    echo -e "${CYAN}----------------------------------------------------------------${NC}"
}

main_menu() {
    while true; do
        load_settings
        show_status_header
        echo "  1. 安装 / 重装 WireProxy 本地 Socks5 模式（推荐，配合 xboard-node）"
        echo "  2. 安装 / 重装 WireGuard 网卡模式（仅 IPv6 / 仅 IPv4 / 双栈）"
        echo "  3. 查看 / 导出 xboard-node 分流配置（Sing-box / Xray 双内核）"
        echo "  4. 检测流媒体 & AI 解锁状态（ChatGPT / Claude / Gemini / Netflix / Disney+）"
        echo "  5. systemd 服务与状态管理（启停 / 重启 / 日志）"
        echo "  6. 刷新 WARP 连接 / 重新注册账号 / 绑定 WARP+ Key"
        echo "  7. 完全卸载 WARP 及所有配置"
        echo "  0. 退出"
        echo -e "${CYAN}================================================================${NC}"
        read -rp "请输入选项 [0-7]: " choice

        case "${choice}" in
            1) setup_wireproxy_mode; pause_menu ;;
            2) setup_wireguard_mode; pause_menu ;;
            3) show_xboard_config_menu; pause_menu ;;
            4) unlock_check_menu; pause_menu ;;
            5) service_manage_menu; pause_menu ;;
            6) refresh_account_or_ip; pause_menu ;;
            7) uninstall_all ;;
            0) exit 0 ;;
            *) log_err "无效输入，请输入 0-7"; sleep 1 ;;
        esac
    done
}

# -------------------------- 命令行子命令入口 ----------------------------------
main() {
    check_root
    check_os_and_arch
    load_settings
    install_self_shortcut

    case "${1:-}" in
        ""|menu)
            main_menu
            ;;
        status)
            show_status_header
            show_quick_warp_trace
            ;;
        check)
            if systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
                run_unlock_check_target "WireProxy Socks5 (127.0.0.1:${SOCKS_PORT})" -x "socks5h://127.0.0.1:${SOCKS_PORT}"
            fi
            run_unlock_check_target "本机/网卡 IPv4 出口" -4
            run_unlock_check_target "本机/网卡 IPv6 出口" -6
            ;;
        xboard)
            show_xboard_config_menu
            ;;
        restart)
            systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null && systemctl restart "${WIREPROXY_SERVICE}" && log_ok "WireProxy 已重启"
            systemctl is-active --quiet "${WG_SERVICE}" 2>/dev/null && systemctl restart "${WG_SERVICE}" && log_ok "WireGuard 已重启"
            ;;
        uninstall)
            uninstall_all
            ;;
        *)
            echo "用法: warp-unlock [menu|status|check|xboard|restart|uninstall]"
            exit 1
            ;;
    esac
}

main "$@"
