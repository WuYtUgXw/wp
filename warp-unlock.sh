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
#   6. 定时自动巡检 + 掉解锁自动轮换 Endpoint / 重新注册换 IP (systemd timer)
#   7. AI 异地分流端 & 接收端（独立加密隧道 + IP 白名单 + 双通道 xboard-node 分流）
# ==============================================================================

set -uo pipefail

# -------------------------- 常量与路径定义 ------------------------------------
readonly SCRIPT_VERSION="2.1.0"
readonly WORK_DIR="/etc/warp-unlock"
readonly SETTINGS_FILE="${WORK_DIR}/settings.env"
readonly WGCF_BIN="/usr/local/bin/wgcf"
readonly WIREPROXY_BIN="/usr/local/bin/wireproxy"
readonly SINGBOX_BIN="/usr/local/bin/warp-sing-box"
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
readonly WATCHDOG_SERVICE="warp-unlock-watchdog"
readonly WATCHDOG_UNIT="/etc/systemd/system/${WATCHDOG_SERVICE}.service"
readonly WATCHDOG_TIMER_UNIT="/etc/systemd/system/${WATCHDOG_SERVICE}.timer"
readonly WATCHDOG_LOG="/var/log/warp-unlock-watchdog.log"
readonly WATCHDOG_LOCK="/run/warp-unlock-watchdog.lock"

# AI 异地分流端 & 接收端相关路径
readonly AI_FWD_SERVICE="warp-ai-forwarder"
readonly AI_FWD_UNIT="/etc/systemd/system/${AI_FWD_SERVICE}.service"
readonly AI_FWD_CONF="${WORK_DIR}/ai-forwarder.json"
readonly AI_FWD_PEERS="${WORK_DIR}/ai-forwarder-peers.txt"

readonly AI_RECV_SERVICE="warp-ai-receiver"
readonly AI_RECV_UNIT="/etc/systemd/system/${AI_RECV_SERVICE}.service"
readonly AI_RECV_CONF="${WORK_DIR}/ai-receiver.json"
readonly AI_RECV_ALLOWLIST="${WORK_DIR}/ai-receiver-allowlist.txt"
readonly AI_RECV_FW_CHAIN="WARP_AI_ALLOW"
readonly AI_RECV_FW_CHAIN6="WARP_AI_ALLOW6"

# Cloudflare WARP 官方 Anycast Endpoint 轮换池（含多端口绕过机房 UDP 2408 封锁）
readonly -a WARP_ENDPOINTS_V4=(
    "162.159.192.1:2408"
    "162.159.193.1:500"
    "162.159.195.1:4500"
    "188.114.96.1:2408"
    "188.114.97.1:854"
    "188.114.98.1:1701"
    "162.159.192.2:894"
    "162.159.193.2:2408"
)
readonly -a WARP_ENDPOINTS_V6=(
    "[2606:4700:d0::a29f:c001]:2408"
    "[2606:4700:d0::a29f:c101]:500"
    "[2606:4700:d0::a29f:c301]:4500"
    "[2606:4700:d0::a29f:c002]:854"
)

# Fallback 版本（防止 GitHub API 限流时无法获取 latest）
readonly WGCF_FALLBACK_VER="2.2.25"
readonly WIREPROXY_FALLBACK_VER="1.0.9"
readonly SINGBOX_FALLBACK_VER="1.11.4"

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
HAS_WARP_PLUS="false"
WATCHDOG_INTERVAL="30m"
WATCHDOG_TARGETS="youtube,chatgpt,gemini,netflix_full"
WATCHDOG_MAX_RETRIES="5"
WATCHDOG_COOLDOWN="8"
ENDPOINT_INDEX="0"

# AI 异地分流端默认配置
AI_FWD_PORT="40001"
AI_FWD_MODE="active"
AI_FWD_ACTIVE=""

# AI 异地接收端默认配置
AI_RECV_PORT="41000"
AI_RECV_PASS=""
AI_RECV_EGRESS="direct"
AI_RECV_FW_ENABLED="true"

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
HAS_WARP_PLUS="${HAS_WARP_PLUS}"
WATCHDOG_INTERVAL="${WATCHDOG_INTERVAL}"
WATCHDOG_TARGETS="${WATCHDOG_TARGETS}"
WATCHDOG_MAX_RETRIES="${WATCHDOG_MAX_RETRIES}"
WATCHDOG_COOLDOWN="${WATCHDOG_COOLDOWN}"
ENDPOINT_INDEX="${ENDPOINT_INDEX}"
AI_FWD_PORT="${AI_FWD_PORT}"
AI_FWD_MODE="${AI_FWD_MODE}"
AI_FWD_ACTIVE="${AI_FWD_ACTIVE}"
AI_RECV_PORT="${AI_RECV_PORT}"
AI_RECV_PASS="${AI_RECV_PASS}"
AI_RECV_EGRESS="${AI_RECV_EGRESS}"
AI_RECV_FW_ENABLED="${AI_RECV_FW_ENABLED}"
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
    LOCAL_V4="$(ip -4 route get 1.1.1.1 2>/dev/null | grep -v " dev ${WG_IFACE} " | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)"
    LOCAL_V6="$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | grep -v " dev ${WG_IFACE} " | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)"
    [[ "${LOCAL_V4}" == "172.16.0.2" ]] && LOCAL_V4=""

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
    local endpoint_override="${1:-}"
    extract_wgcf_fields || return 1
    detect_host_network
    [[ -n "${endpoint_override}" ]] && WARP_ENDPOINT="${endpoint_override}"

    local addr_line="${WG_ADDR_V4}"
    [[ -n "${WG_ADDR_V6}" ]] && addr_line="${WG_ADDR_V4}, ${WG_ADDR_V6}"

    cat > "${WIREPROXY_CONF}" <<EOF
[Interface]
PrivateKey = ${WG_PRIV_KEY}
Address = ${addr_line}
DNS = 1.1.1.1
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

    if [[ -x "${WIREPROXY_BIN}" ]] && ! "${WIREPROXY_BIN}" -n -c "${WIREPROXY_CONF}" >/dev/null 2>&1; then
        # 兼容部分旧版 wireproxy 不接受逗号分隔 Address，自动回退为仅 IPv4 Address
        sed -i "s|^Address = .*|Address = ${WG_ADDR_V4}|" "${WIREPROXY_CONF}"
    fi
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

    # 防止与 WireGuard 网卡模式共用同 WARP 账号互踢及路由死循环
    if systemctl is-active --quiet "${WG_SERVICE}" 2>/dev/null; then
        log_warn "检测到 WireGuard 网卡模式正在运行，为避免与 WireProxy 共用账号互踢，将先停止网卡模式..."
        systemctl stop "${WG_SERVICE}" 2>/dev/null || true
        systemctl disable "${WG_SERVICE}" 2>/dev/null || true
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
        local trace warp_stat warp_ip connected="false"
        local try_eps=()
        if [[ -n "${LOCAL_V4}" || -n "${HOST_V4}" ]]; then
            try_eps=("${WARP_ENDPOINT}" "${WARP_ENDPOINTS_V4[@]}")
        else
            try_eps=("${WARP_ENDPOINT}" "${WARP_ENDPOINTS_V6[@]}")
        fi

        local ep_idx=0 ep
        for ep in "${try_eps[@]}"; do
            if (( ep_idx > 0 )); then
                log_warn "当前 Endpoint 暂未连通，正在自动尝试备用 Endpoint: ${ep} ..."
                build_wireproxy_config "${ep}" || continue
                systemctl restart "${WIREPROXY_SERVICE}"
                sleep 2
            fi
            trace="$(curl -fsSL --max-time 6 -x "socks5h://127.0.0.1:${SOCKS_PORT}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
            warp_stat="$(echo "${trace}" | awk -F= '$1=="warp"{print $2}')"
            warp_ip="$(echo "${trace}" | awk -F= '$1=="ip"{print $2}')"
            if [[ "${warp_stat}" == "on" || "${warp_stat}" == "plus" ]]; then
                connected="true"
                save_settings
                log_ok "WARP 隧道连通正常！(Endpoint: ${WARP_ENDPOINT}, warp=${warp_stat}, 出口 IP: ${warp_ip})"
                break
            fi
            ep_idx=$((ep_idx + 1))
            (( ep_idx >= 5 )) && break
        done

        if [[ "${connected}" != "true" ]]; then
            log_warn "WireProxy 进程已运行，但多个 Endpoint 均未握手成功（可能机房屏蔽了 WARP UDP 端口或需稍后重试）。"
            log_warn "请查看详细日志: journalctl -u ${WIREPROXY_SERVICE} -n 25 --no-pager"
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
    local endpoint_override="${2:-}"
    extract_wgcf_fields || return 1
    detect_host_network
    [[ -n "${endpoint_override}" ]] && WARP_ENDPOINT="${endpoint_override}"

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
            post_up="PostUp = sysctl -w net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.default.rp_filter=2 >/dev/null 2>&1 || true"
            if [[ -n "${LOCAL_V4}" ]]; then
                post_up+=$'\n'"PostUp = ip -4 rule add from ${LOCAL_V4} lookup main"
                post_down="PostDown = ip -4 rule delete from ${LOCAL_V4} lookup main"
            fi
            ;;
        dual)
            allowed_ips="0.0.0.0/0, ::/0"
            post_up="PostUp = sysctl -w net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.default.rp_filter=2 >/dev/null 2>&1 || true"$'\n'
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

    # 防止与 WireProxy 共用同 WARP 账号互踢及路由环路
    if systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
        log_warn "检测到 WireProxy 模式正在运行，为避免与 WireGuard 网卡共用账号互踢，将先停止 WireProxy..."
        systemctl stop "${WIREPROXY_SERVICE}" 2>/dev/null || true
        systemctl disable "${WIREPROXY_SERVICE}" 2>/dev/null || true
    fi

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

    # 3. Sing-box 内核 (xboard-node 标准 protocol+settings 格式)：Custom Outbounds
    cat > "${XBOARD_EXPORT_DIR}/singbox-custom-outbounds.json" <<EOF
[
  {
    "tag": "warp-socks5",
    "protocol": "socks",
    "settings": {
      "server": "127.0.0.1",
      "server_port": ${SOCKS_PORT}
    }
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

    # 6. 双通道分离 [Sing-box (xboard-node 标准 protocol+settings 格式)]: 流媒体走本地 WARP + AI 走异地接收端
    cat > "${XBOARD_EXPORT_DIR}/dual-singbox-custom-outbounds.json" <<EOF
[
  {
    "tag": "warp-socks5",
    "protocol": "socks",
    "settings": {
      "server": "127.0.0.1",
      "server_port": ${SOCKS_PORT}
    }
  },
  {
    "tag": "ai-remote",
    "protocol": "socks",
    "settings": {
      "server": "127.0.0.1",
      "server_port": ${AI_FWD_PORT}
    }
  }
]
EOF

    cat > "${XBOARD_EXPORT_DIR}/dual-singbox-custom-routes.json" <<'EOF'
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
      "bard.google.com",
      "generativelanguage.googleapis.com",
      "aistudio.google.com",
      "ai.google.dev",
      "notebooklm.google.com",
      "makersuite.google.com",
      "proactivebackend-pa.googleapis.com",
      "perplexity.ai",
      "grok.com",
      "x.ai",
      "copilot.microsoft.com",
      "sydney.bing.com"
    ],
    "outbound": "ai-remote"
  },
  {
    "domain_suffix": [
      "youtube.com",
      "youtu.be",
      "googlevideo.com",
      "ytimg.com",
      "ggpht.com",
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

    # 7. 双通道分离 [Xray-core]: 流媒体走本地 WARP + AI 走异地接收端
    cat > "${XBOARD_EXPORT_DIR}/dual-xray-custom-outbounds.json" <<EOF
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
  },
  {
    "tag": "ai-remote",
    "protocol": "socks",
    "settings": {
      "servers": [
        {
          "address": "127.0.0.1",
          "port": ${AI_FWD_PORT}
        }
      ]
    }
  }
]
EOF

    cat > "${XBOARD_EXPORT_DIR}/dual-xray-custom-routes.json" <<'EOF'
[
  {
    "type": "field",
    "outboundTag": "ai-remote",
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
      "domain:bard.google.com",
      "domain:generativelanguage.googleapis.com",
      "domain:aistudio.google.com",
      "domain:ai.google.dev",
      "domain:notebooklm.google.com",
      "domain:makersuite.google.com",
      "domain:proactivebackend-pa.googleapis.com",
      "domain:perplexity.ai",
      "domain:grok.com",
      "domain:x.ai",
      "domain:copilot.microsoft.com",
      "domain:sydney.bing.com"
    ]
  },
  {
    "type": "field",
    "outboundTag": "warp-socks5",
    "domain": [
      "domain:youtube.com",
      "domain:youtu.be",
      "domain:googlevideo.com",
      "domain:ytimg.com",
      "domain:ggpht.com",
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

    # 8. 双通道分离 [xboard-node 后端本地 config.yml YAML 片段]
    cat > "${XBOARD_EXPORT_DIR}/dual-xboard-config-snippet.yml" <<EOF
# 将以下片段合并到 xboard-node 后端本地 config.yml 的 kernel_config 下
# 说明:
#   - warp-socks5 (127.0.0.1:${SOCKS_PORT}) : 本机 WARP 出口，负责本地流媒体解锁
#   - ai-remote   (127.0.0.1:${AI_FWD_PORT}) : AI 异地分流端出口，负责 AI 异地解锁 (JP/SG/US)
kernel_config:
  custom_outbounds:
    - tag: "warp-socks5"
      protocol: "socks5"
      settings:
        servers:
          - address: "127.0.0.1"
            port: ${SOCKS_PORT}
    - tag: "ai-remote"
      protocol: "socks5"
      settings:
        servers:
          - address: "127.0.0.1"
            port: ${AI_FWD_PORT}
  custom_routes:
    rules:
      - type: "field"
        outboundTag: "ai-remote"
        domain:
          - "domain:openai.com"
          - "domain:chatgpt.com"
          - "domain:oaistatic.com"
          - "domain:oaiusercontent.com"
          - "domain:sora.com"
          - "domain:anthropic.com"
          - "domain:claude.ai"
          - "domain:claude.com"
          - "domain:gemini.google.com"
          - "domain:bard.google.com"
          - "domain:generativelanguage.googleapis.com"
          - "domain:aistudio.google.com"
          - "domain:ai.google.dev"
          - "domain:notebooklm.google.com"
          - "domain:makersuite.google.com"
          - "domain:perplexity.ai"
          - "domain:grok.com"
          - "domain:x.ai"
          - "domain:copilot.microsoft.com"
          - "domain:sydney.bing.com"
      - type: "field"
        outboundTag: "warp-socks5"
        domain:
          - "domain:youtube.com"
          - "domain:youtu.be"
          - "domain:googlevideo.com"
          - "domain:ytimg.com"
          - "domain:ggpht.com"
          - "domain:netflix.com"
          - "domain:netflix.net"
          - "domain:nflxvideo.net"
          - "domain:nflximg.net"
          - "domain:nflxso.net"
          - "domain:nflxext.com"
          - "domain:disneyplus.com"
          - "domain:disney-plus.net"
          - "domain:bamgrid.com"
          - "domain:dssott.com"
          - "domain:hulu.com"
          - "domain:max.com"
          - "domain:hbomax.com"
          - "domain:primevideo.com"
          - "domain:tiktok.com"
          - "domain:tiktokv.com"
          - "domain:tiktokcdn.com"
EOF
}

show_xboard_config_menu() {
    generate_xboard_configs
    echo ""
    echo -e "${BOLD}=== xboard-node 分流配置导出 ===${NC}"
    echo -e "  本地 WARP 流媒体口 : ${GREEN}127.0.0.1:${SOCKS_PORT}${NC} (tag: warp-socks5)"
    echo -e "  异地 AI 分流本地口 : ${GREEN}127.0.0.1:${AI_FWD_PORT}${NC} (tag: ai-remote)"
    echo -e "  所有导出文件目录   : ${CYAN}${XBOARD_EXPORT_DIR}${NC}"
    echo ""
    echo -e "${BOLD}【推荐：双通道分离（流媒体留本地 WARP + AI 走异地接收端）】${NC}"
    echo "  1) 双通道 - Sing-box 内核 JSON（面板自定义出站 + 自定义路由）"
    echo "  2) 双通道 - Xray-core 内核 JSON（面板自定义出站 + 自定义路由）"
    echo "  3) 双通道 - xboard-node 后端本地 config.yml YAML 片段"
    echo ""
    echo -e "${BOLD}【单通道（流媒体与 AI 同走本机 WARP，适合 JP/SG/US 节点）】${NC}"
    echo "  4) 单通道 - Sing-box 内核 JSON"
    echo "  5) 单通道 - Xray-core 内核 JSON"
    echo "  6) WireGuard 仅 IPv6 网卡模式出站参考"
    echo "  0) 返回"
    read -rp "请选择 [0-6]: " k_choice

    case "${k_choice}" in
        1)
            echo ""
            echo -e "${YELLOW}--- [双通道 Sing-box] Custom Outbounds ---${NC}"
            cat "${XBOARD_EXPORT_DIR}/dual-singbox-custom-outbounds.json"
            echo ""
            echo -e "${YELLOW}--- [双通道 Sing-box] Custom Routes ---${NC}"
            cat "${XBOARD_EXPORT_DIR}/dual-singbox-custom-routes.json"
            ;;
        2)
            echo ""
            echo -e "${YELLOW}--- [双通道 Xray] Custom Outbounds ---${NC}"
            cat "${XBOARD_EXPORT_DIR}/dual-xray-custom-outbounds.json"
            echo ""
            echo -e "${YELLOW}--- [双通道 Xray] Custom Routes ---${NC}"
            cat "${XBOARD_EXPORT_DIR}/dual-xray-custom-routes.json"
            ;;
        3)
            echo ""
            echo -e "${YELLOW}--- [双通道] xboard-node 后端 config.yml 片段 ---${NC}"
            cat "${XBOARD_EXPORT_DIR}/dual-xboard-config-snippet.yml"
            ;;
        4)
            echo ""
            echo -e "${YELLOW}--- [单通道 Sing-box] Custom Outbounds ---${NC}"
            cat "${XBOARD_EXPORT_DIR}/singbox-custom-outbounds.json"
            echo ""
            echo -e "${YELLOW}--- [单通道 Sing-box] Custom Routes ---${NC}"
            cat "${XBOARD_EXPORT_DIR}/singbox-custom-routes.json"
            ;;
        5)
            echo ""
            echo -e "${YELLOW}--- [单通道 Xray] Custom Outbounds ---${NC}"
            cat "${XBOARD_EXPORT_DIR}/xray-custom-outbounds.json"
            echo ""
            echo -e "${YELLOW}--- [单通道 Xray] Custom Routes ---${NC}"
            cat "${XBOARD_EXPORT_DIR}/xray-custom-routes.json"
            ;;
        6)
            echo ""
            echo -e "${YELLOW}--- WireGuard 仅 IPv6 网卡模式出站参考（路由 outbound 改为 warp-ipv6）---${NC}"
            cat "${XBOARD_EXPORT_DIR}/nic-ipv6-outbound-reference.json"
            ;;
        0) return 0 ;;
        *) log_err "无效选项" ;;
    esac
}

# -------------------------- 流媒体与 AI 解锁检测 ------------------------------
readonly CHROME_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

# 1) YouTube 不送中检测（返回 0=通过 / 1=失败，输出详情到 PROBE_MSG）
probe_youtube() {
    local extra_args=("$@")
    local yt_body yt_gl
    yt_body="$(curl -sL --max-time 10 "${extra_args[@]}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -A "${CHROME_UA}" \
        "https://www.youtube.com/premium" 2>/dev/null || true)"

    if [[ -z "${yt_body}" ]]; then
        PROBE_MSG="${RED}连接超时或失败${NC}"
        return 1
    fi

    yt_gl="$(echo "${yt_body}" | grep -Eo '"INNERTUBE_CONTEXT_GL":"[A-Z]{2}"' | head -n1 | cut -d'"' -f4 || true)"

    if echo "${yt_body}" | grep -qi "www\.google\.cn" || [[ "${yt_gl}" == "CN" ]]; then
        PROBE_MSG="${RED}未通过（已送中: CN）${NC}"
        return 1
    fi

    if echo "${yt_body}" | grep -qiE "YouTube Premium is not available in your country|Not available in your country"; then
        PROBE_MSG="${RED}未通过（地区受限/疑似送中: ${yt_gl:-不可用}）${NC}"
        return 1
    fi

    if [[ -n "${yt_gl}" ]]; then
        PROBE_MSG="${GREEN}通过（未送中，归属地区: ${yt_gl}）${NC}"
        return 0
    fi

    if echo "${yt_body}" | grep -qiE "ytcfg\.set|YouTube Premium"; then
        PROBE_MSG="${GREEN}通过（未送中，页面正常）${NC}"
        return 0
    fi

    PROBE_MSG="${RED}未通过（页面异常，无法确认地区）${NC}"
    return 1
}

# 2) ChatGPT / GPT 正常访问检测（API 地区 + Web 端穿透 Cloudflare 校验）
probe_chatgpt() {
    local extra_args=("$@")
    local oai_api trace_out loc web_resp web_code web_body
    oai_api="$(curl -s --max-time 10 "${extra_args[@]}" "https://api.openai.com/v1/models" 2>/dev/null || true)"
    trace_out="$(curl -s --max-time 8 "${extra_args[@]}" -A "${CHROME_UA}" "https://chatgpt.com/cdn-cgi/trace" 2>/dev/null || true)"
    loc="$(echo "${trace_out}" | awk -F= '$1=="loc"{print $2}')"

    if echo "${oai_api}" | grep -qi "unsupported_country_region_territory"; then
        PROBE_MSG="${RED}未通过（地区不支持: ${loc:-未知}）${NC}"
        return 1
    fi

    if [[ -n "${loc}" && "${loc}" =~ ^(CN|HK|MO|RU|BY|KP|IR)$ ]]; then
        PROBE_MSG="${RED}未通过（地区不支持: ${loc}）${NC}"
        return 1
    fi

    if ! echo "${oai_api}" | grep -qiE "invalid_request_error|missing_bearer|You didn't provide an API key"; then
        PROBE_MSG="${RED}未通过（OpenAI 接口不可达或被拦截）${NC}"
        return 1
    fi

    # 检查 Web 端是否被 Cloudflare 拦截或拒绝访问
    web_resp="$(curl -sL --max-time 10 "${extra_args[@]}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -A "${CHROME_UA}" \
        -w "\n__HTTP_CODE__:%{http_code}" \
        "https://chatgpt.com/backend-api/models" 2>/dev/null || true)"
    web_code="$(echo "${web_resp}" | awk -F: '/^__HTTP_CODE__:/{print $2}' | tail -n1)"
    web_body="$(echo "${web_resp}" | sed '/^__HTTP_CODE__:/d')"

    if echo "${web_body}" | grep -qiE "unsupported_country|Access denied|unable to access"; then
        PROBE_MSG="${RED}未通过（Web 端拒绝访问: ${loc:-未知}）${NC}"
        return 1
    fi

    # 如果收到 OpenAI 应用层 JSON (如 {"detail":...}) 或 200/401，说明已穿透 Cloudflare 正常可达
    if [[ "${web_code}" == "200" || "${web_code}" == "401" ]] || echo "${web_body}" | grep -qi '"detail"'; then
        PROBE_MSG="${GREEN}通过（正常访问，地区: ${loc:-OK}，Web + API 可达）${NC}"
        return 0
    fi

    # 兜底检测 chatgpt.com 首页（排除 CF 拦截页）
    local home_resp home_code home_body
    home_resp="$(curl -sL --max-time 10 "${extra_args[@]}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -A "${CHROME_UA}" \
        -w "\n__HTTP_CODE__:%{http_code}" \
        "https://chatgpt.com/" 2>/dev/null || true)"
    home_code="$(echo "${home_resp}" | awk -F: '/^__HTTP_CODE__:/{print $2}' | tail -n1)"
    home_body="$(echo "${home_resp}" | sed '/^__HTTP_CODE__:/d')"

    if [[ "${home_code}" == "200" ]] && ! echo "${home_body}" | grep -qiE "Just a moment|cf-browser-verification|Access denied"; then
        PROBE_MSG="${GREEN}通过（正常访问，地区: ${loc:-OK}）${NC}"
        return 0
    fi

    PROBE_MSG="${YELLOW}未通过（API 可达但 Web 端触发盾/403，地区: ${loc:-未知}，HTTP ${web_code:-000}）${NC}"
    return 1
}

# 3) Google Gemini 网页版正常访问检测（gemini.google.com/app + Google 地区校验）
probe_gemini_web() {
    local extra_args=("$@")
    local gem_resp gem_meta gem_code gem_url gem_body api_body cf_loc
    cf_loc="$(curl -s --max-time 6 "${extra_args[@]}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | awk -F= '$1=="loc"{print $2}' || true)"

    gem_resp="$(curl -sL --max-time 10 "${extra_args[@]}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -A "${CHROME_UA}" \
        -w "\n__META__:%{http_code} %{url_effective}" \
        "https://gemini.google.com/app" 2>/dev/null || true)"

    if [[ -z "${gem_resp}" ]]; then
        PROBE_MSG="${RED}连接超时或失败${NC}"
        return 1
    fi

    gem_meta="$(echo "${gem_resp}" | grep '^__META__:' | tail -n1 | sed 's/^__META__://')"
    gem_code="$(echo "${gem_meta}" | awk '{print $1}')"
    gem_url="$(echo "${gem_meta}" | awk '{print $2}')"
    gem_body="$(echo "${gem_resp}" | sed '/^__META__:/d')"

    # 明确判定为地区不支持的情况
    if echo "${gem_url}" | grep -qiE "gemini\.google\.com/faq|support\.google\.com|sorry/index" \
        || echo "${gem_body}" | grep -qiE "not available in your country|isn't currently supported|45631641,null,false|unusual traffic"; then
        PROBE_MSG="${RED}未通过（网页版地区受限或触发验证）${NC}"
        return 1
    fi

    # 结合 Google Generative Language 接口做 IP 地理围栏复核
    api_body="$(curl -s --max-time 8 "${extra_args[@]}" "https://generativelanguage.googleapis.com/v1beta/models" 2>/dev/null || true)"
    if echo "${api_body}" | grep -qi "User location is not supported"; then
        PROBE_MSG="${RED}未通过（Google 判定当前 IP 地区不支持: ${cf_loc:-未知}）${NC}"
        return 1
    fi

    if [[ -n "${cf_loc}" && "${cf_loc}" =~ ^(CN|HK|MO|RU|BY)$ ]]; then
        PROBE_MSG="${RED}未通过（出口地区不支持 Gemini: ${cf_loc}）${NC}"
        return 1
    fi

    # 网页版明确解锁特征（旧标记或 200 正常落盘且 Google 地区接口放行）
    if echo "${gem_body}" | grep -q "45631641,null,true"; then
        PROBE_MSG="${GREEN}通过（网页版已解锁，地区: ${cf_loc:-OK}）${NC}"
        return 0
    fi

    if [[ "${gem_code}" == "200" ]] \
        && echo "${gem_url}" | grep -qiE "gemini\.google\.com|accounts\.google\.com" \
        && echo "${api_body}" | grep -qiE "API key|unregistered callers|PERMISSION_DENIED|INVALID_ARGUMENT"; then
        PROBE_MSG="${GREEN}通过（网页版可正常访问，地区: ${cf_loc:-OK}）${NC}"
        return 0
    fi

    PROBE_MSG="${RED}未通过（网页版状态异常 HTTP ${gem_code:-000}）${NC}"
    return 1
}

# 4) Netflix 非自制剧支持检测（双非自制剧片源 81280792 & 70143836 + 自制剧 80018499，跟随跳转并提取片库地区）
probe_netflix() {
    local require_full="${1:-true}"
    shift
    local extra_args=("$@")

    local r1 r2 r_orig c1 u1 c2 u2 c_orig region
    r1="$(curl -sL -o /dev/null -w '%{http_code} %{url_effective}' --max-time 10 "${extra_args[@]}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -A "${CHROME_UA}" \
        "https://www.netflix.com/title/81280792" 2>/dev/null || echo "000 ")"
    c1="$(echo "${r1}" | awk '{print $1}')"
    u1="$(echo "${r1}" | awk '{print $2}')"

    c2="000"
    u2=""
    if [[ "${c1}" != "200" ]]; then
        r2="$(curl -sL -o /dev/null -w '%{http_code} %{url_effective}' --max-time 10 "${extra_args[@]}" \
            -H "Accept-Language: en-US,en;q=0.9" \
            -A "${CHROME_UA}" \
            "https://www.netflix.com/title/70143836" 2>/dev/null || echo "000 ")"
        c2="$(echo "${r2}" | awk '{print $1}')"
        u2="$(echo "${r2}" | awk '{print $2}')"
    fi

    extract_nf_region() {
        local url="$1"
        local code
        code="$(echo "${url}" | sed -nE 's#https?://www\.netflix\.com/([a-zA-Z]{2})(-[a-zA-Z]{2})?/title/.*#\1#p' | tr '[:lower:]' '[:upper:]')"
        echo "${code:-US}"
    }

    if [[ "${c1}" == "200" ]]; then
        region="$(extract_nf_region "${u1}")"
        PROBE_MSG="${GREEN}通过（完整解锁非自制剧，片库地区: ${region}）${NC}"
        return 0
    elif [[ "${c2}" == "200" ]]; then
        region="$(extract_nf_region "${u2}")"
        PROBE_MSG="${GREEN}通过（完整解锁非自制剧，片库地区: ${region}）${NC}"
        return 0
    fi

    r_orig="$(curl -sL -o /dev/null -w '%{http_code} %{url_effective}' --max-time 10 "${extra_args[@]}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -A "${CHROME_UA}" \
        "https://www.netflix.com/title/80018499" 2>/dev/null || echo "000 ")"
    c_orig="$(echo "${r_orig}" | awk '{print $1}')"

    if [[ "${c_orig}" == "200" ]]; then
        if [[ "${require_full}" == "true" ]]; then
            PROBE_MSG="${YELLOW}未通过（仅解锁自制剧，不支持非自制剧）${NC}"
            return 1
        else
            PROBE_MSG="${YELLOW}仅解锁自制剧 (Originals Only)${NC}"
            return 0
        fi
    elif [[ "${c1}" == "403" || "${c2}" == "403" || "${c_orig}" == "403" ]]; then
        PROBE_MSG="${RED}未通过（IP 被 Netflix 封锁 / 403）${NC}"
        return 1
    else
        PROBE_MSG="${RED}未通过（访问异常 Full:${c1}/${c2} Orig:${c_orig}）${NC}"
        return 1
    fi
}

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

    local ok_yt=0 ok_gpt=0 ok_gem=0 ok_nf=0

    # 2. YouTube 送中检测
    PROBE_MSG=""
    if probe_youtube "${extra_args[@]}"; then ok_yt=1; fi
    echo -e "  YouTube  : ${PROBE_MSG}"

    # 3. ChatGPT / GPT 正常访问检测
    PROBE_MSG=""
    if probe_chatgpt "${extra_args[@]}"; then ok_gpt=1; fi
    echo -e "  ChatGPT  : ${PROBE_MSG}"

    # 4. Google Gemini 网页版检测
    PROBE_MSG=""
    if probe_gemini_web "${extra_args[@]}"; then ok_gem=1; fi
    echo -e "  Gemini   : ${PROBE_MSG}"

    # 5. Netflix 非自制剧检测
    PROBE_MSG=""
    if probe_netflix true "${extra_args[@]}"; then ok_nf=1; fi
    echo -e "  Netflix  : ${PROBE_MSG}"

    # 6. 附加参考项：Sora / Claude / Disney+
    local sora_code
    sora_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "${extra_args[@]}" \
        -A "${CHROME_UA}" "https://sora.com" 2>/dev/null || echo "000")"
    if [[ "${ok_gpt}" -eq 0 ]]; then
        echo -e "  Sora     : ${RED}未解锁或受限 (HTTP ${sora_code})${NC}"
    elif [[ "${sora_code}" == "200" || "${sora_code}" == "301" || "${sora_code}" == "302" || "${sora_code}" == "307" ]]; then
        echo -e "  Sora     : ${GREEN}可达 (${loc} / HTTP ${sora_code})${NC}"
    else
        echo -e "  Sora     : ${YELLOW}可能触发盾 (HTTP ${sora_code})${NC}"
    fi

    local claude_code claude_hdr
    claude_hdr="$(curl -sI --max-time 8 "${extra_args[@]}" \
        -A "${CHROME_UA}" "https://claude.ai/login" 2>/dev/null || true)"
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

    local dp_code dp_loc
    dp_loc="$(curl -sI --max-time 8 "${extra_args[@]}" \
        -A "${CHROME_UA}" "https://www.disneyplus.com/" 2>/dev/null || true)"
    dp_code="$(echo "${dp_loc}" | awk 'NR==1{print $2}')"
    if echo "${dp_loc}" | grep -qi "unavailable"; then
        echo -e "  Disney+  : ${RED}未解锁（地区不可用）${NC}"
    elif [[ "${dp_code}" == "200" || "${dp_code}" == "301" || "${dp_code}" == "302" || "${dp_code}" == "307" ]]; then
        echo -e "  Disney+  : ${GREEN}可达 / 支持地区 (HTTP ${dp_code})${NC}"
    else
        echo -e "  Disney+  : ${RED}未解锁或受限 (HTTP ${dp_code:-000})${NC}"
    fi

    # 7. 核心 4 项达标汇总
    local s_yt s_gpt s_gem s_nf
    (( ok_yt  == 1 )) && s_yt="${GREEN}YouTube不送中✓${NC}" || s_yt="${RED}YouTube不送中✗${NC}"
    (( ok_gpt == 1 )) && s_gpt="${GREEN}GPT✓${NC}"         || s_gpt="${RED}GPT✗${NC}"
    (( ok_gem == 1 )) && s_gem="${GREEN}Gemini网页版✓${NC}" || s_gem="${RED}Gemini网页版✗${NC}"
    (( ok_nf  == 1 )) && s_nf="${GREEN}Netflix非自制剧✓${NC}" || s_nf="${RED}Netflix非自制剧✗${NC}"
    echo -e "  ${BOLD}核心汇总${NC} : [${s_yt}] [${s_gpt}] [${s_gem}] [${s_nf}]"
}

unlock_check_menu() {
    echo ""
    echo -e "${BOLD}=== 流媒体 & AI 解锁检测 ===${NC}"
    echo "  1) 自动检测当前所有已启用通道（本机 WARP + 异地 AI 通道 + 本机直连）"
    echo "  2) 仅检测本机 WireProxy Socks5 (127.0.0.1:${SOCKS_PORT})"
    echo "  3) 仅检测异地 AI 分流通道 (127.0.0.1:${AI_FWD_PORT})"
    echo "  4) 仅检测本机直连 / WireGuard 网卡 (IPv4 & IPv6)"
    echo "  5) 调用社区完整检测脚本 (check.unlock.media)"
    echo "  0) 返回"
    read -rp "请选择 [0-5]: " c_choice

    case "${c_choice}" in
        1)
            if systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
                run_unlock_check_target "本机 WARP WireProxy (127.0.0.1:${SOCKS_PORT})" -x "socks5h://127.0.0.1:${SOCKS_PORT}"
            fi
            if systemctl is-active --quiet "${AI_FWD_SERVICE}" 2>/dev/null; then
                run_unlock_check_target "异地 AI 分流通道 (127.0.0.1:${AI_FWD_PORT})" -x "socks5h://127.0.0.1:${AI_FWD_PORT}"
            fi
            run_unlock_check_target "本机/网卡 IPv4 出口" -4
            run_unlock_check_target "本机/网卡 IPv6 出口" -6
            ;;
        2)
            if ! systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
                log_warn "WireProxy 服务当前未运行。"
                return 1
            fi
            run_unlock_check_target "本机 WARP WireProxy (127.0.0.1:${SOCKS_PORT})" -x "socks5h://127.0.0.1:${SOCKS_PORT}"
            ;;
        3)
            if ! systemctl is-active --quiet "${AI_FWD_SERVICE}" 2>/dev/null; then
                log_warn "AI 异地分流端服务当前未运行。"
                return 1
            fi
            run_unlock_check_target "异地 AI 分流通道 (127.0.0.1:${AI_FWD_PORT})" -x "socks5h://127.0.0.1:${AI_FWD_PORT}"
            ;;
        4)
            run_unlock_check_target "本机/网卡 IPv4 出口" -4
            run_unlock_check_target "本机/网卡 IPv6 出口" -6
            ;;
        5)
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

uninstall_wireproxy_mode() {
    if [[ ! -f "${WIREPROXY_UNIT}" && ! -f "${WIREPROXY_CONF}" ]]; then
        log_warn "当前未安装 WireProxy 模式。"
        return 0
    fi
    if systemctl list-unit-files | grep -q "^${WIREPROXY_SERVICE}.service"; then
        systemctl stop "${WIREPROXY_SERVICE}" 2>/dev/null || true
        systemctl disable "${WIREPROXY_SERVICE}" 2>/dev/null || true
    fi
    rm -f "${WIREPROXY_UNIT}" "${WIREPROXY_CONF}"
    systemctl daemon-reload
    log_ok "已单独卸载 [1] WireProxy 本地 Socks5 模式（保留 WARP 账号、WireGuard 网卡及 AI 异地分流）。"
}

uninstall_wireguard_mode() {
    if [[ ! -f "${WG_CONF}" ]]; then
        log_warn "当前未安装 WireGuard 网卡模式。"
        return 0
    fi
    systemctl stop "${WG_SERVICE}" 2>/dev/null || true
    systemctl disable "${WG_SERVICE}" 2>/dev/null || true
    rm -f "${WG_CONF}"
    WG_MODE=""
    save_settings
    systemctl daemon-reload
    log_ok "已单独卸载 [2] WireGuard 网卡模式（保留 WARP 账号、WireProxy 及 AI 异地分流）。"
}

service_manage_menu() {
    echo ""
    echo -e "${BOLD}=== systemd 服务与状态管理（含单独删除模式 1 / 2）===${NC}"
    echo "  1) 启动 / 重启 WireProxy 服务"
    echo "  2) 停止 WireProxy 服务"
    echo "  3) 查看 WireProxy 状态与最近日志"
    echo "  4) 启动 / 重启 WireGuard 网卡 (${WG_IFACE})"
    echo "  5) 停止 WireGuard 网卡 (${WG_IFACE})"
    echo "  6) 查看 WireGuard 状态与接口信息"
    echo "  7) 单独删除 [1] WireProxy 本地 Socks5 模式（不影响其他组件）"
    echo "  8) 单独删除 [2] WireGuard 网卡模式（不影响其他组件）"
    echo "  0) 返回"
    read -rp "请选择 [0-8]: " s_choice

    case "${s_choice}" in
        1)
            [[ -f "${WIREPROXY_UNIT}" ]] || { log_err "尚未安装 WireProxy 服务"; return 1; }
            if systemctl is-active --quiet "${WG_SERVICE}" 2>/dev/null; then
                log_warn "检测到 WireGuard 网卡正在运行，将先停止以避免同账号冲突..."
                systemctl stop "${WG_SERVICE}" 2>/dev/null || true
            fi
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
            if systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
                log_warn "检测到 WireProxy 正在运行，将先停止以避免同账号冲突..."
                systemctl stop "${WIREPROXY_SERVICE}" 2>/dev/null || true
            fi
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
        7)
            read -rp "确认单独删除 [1] WireProxy 模式？[y/N]: " yn
            [[ "${yn,,}" == "y" ]] && uninstall_wireproxy_mode
            ;;
        8)
            read -rp "确认单独删除 [2] WireGuard 网卡模式？[y/N]: " yn
            [[ "${yn,,}" == "y" ]] && uninstall_wireguard_mode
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
                HAS_WARP_PLUS="true"
                save_settings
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

# -------------------------- 自动巡检与自动换 IP 守护 --------------------------
watchdog_log() {
    local ts msg
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    msg="[${ts}] $*"
    echo "${msg}"
    echo "${msg}" >> "${WATCHDOG_LOG}" 2>/dev/null || true
    # 防止日志无限增长，保留最近 1000 行
    if [[ -f "${WATCHDOG_LOG}" ]] && (( $(wc -l < "${WATCHDOG_LOG}") > 1200 )); then
        tail -n 1000 "${WATCHDOG_LOG}" > "${WATCHDOG_LOG}.tmp" && mv -f "${WATCHDOG_LOG}.tmp" "${WATCHDOG_LOG}"
    fi
}

check_single_target() {
    local target="$1"
    shift
    local extra_args=("$@")

    case "${target}" in
        warp)
            local trace warp_st
            trace="$(curl -fsSL --max-time 8 "${extra_args[@]}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
            warp_st="$(echo "${trace}" | awk -F= '$1=="warp"{print $2}')"
            [[ "${warp_st}" == "on" || "${warp_st}" == "plus" ]]
            ;;
        youtube)
            probe_youtube "${extra_args[@]}"
            ;;
        chatgpt)
            probe_chatgpt "${extra_args[@]}"
            ;;
        claude)
            local claude_hdr claude_code
            claude_hdr="$(curl -sI --max-time 8 "${extra_args[@]}" \
                -A "${CHROME_UA}" \
                "https://claude.ai/login" 2>/dev/null || true)"
            claude_code="$(echo "${claude_hdr}" | awk 'NR==1{print $2}')"
            ! echo "${claude_hdr}" | grep -qi "unavailable" && [[ "${claude_code}" == "200" || "${claude_code}" == "302" || "${claude_code}" == "307" ]]
            ;;
        gemini)
            probe_gemini_web "${extra_args[@]}"
            ;;
        netflix_orig)
            probe_netflix false "${extra_args[@]}"
            ;;
        netflix_full)
            probe_netflix true "${extra_args[@]}"
            ;;
        disney)
            local dp_loc dp_code
            dp_loc="$(curl -sI --max-time 8 "${extra_args[@]}" \
                -A "${CHROME_UA}" \
                "https://www.disneyplus.com/" 2>/dev/null || true)"
            dp_code="$(echo "${dp_loc}" | awk 'NR==1{print $2}')"
            ! echo "${dp_loc}" | grep -qi "unavailable" && [[ "${dp_code}" == "200" || "${dp_code}" == "301" || "${dp_code}" == "302" || "${dp_code}" == "307" ]]
            ;;
        *)
            return 0
            ;;
    esac
}

get_active_probe_args() {
    PROBE_CHANNEL=""
    PROBE_ARGS=()

    if systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
        PROBE_CHANNEL="WireProxy (127.0.0.1:${SOCKS_PORT})"
        PROBE_ARGS=(-x "socks5h://127.0.0.1:${SOCKS_PORT}")
        return 0
    fi

    if systemctl is-active --quiet "${WG_SERVICE}" 2>/dev/null; then
        if [[ "${WG_MODE}" == "ipv6" ]]; then
            PROBE_CHANNEL="WireGuard 网卡 (${WG_IFACE} IPv6)"
            PROBE_ARGS=(-6)
        else
            PROBE_CHANNEL="WireGuard 网卡 (${WG_IFACE} IPv4)"
            PROBE_ARGS=(-4)
        fi
        return 0
    fi

    return 1
}

check_all_watchdog_targets() {
    local -a extra_args=("$@")
    local failed_list=()
    local IFS=','
    local targets=()
    read -ra targets <<< "${WATCHDOG_TARGETS}"

    # 始终先校验 WARP 隧道自身连通
    if ! check_single_target "warp" "${extra_args[@]}"; then
        echo "warp"
        return 1
    fi

    for t in "${targets[@]}"; do
        t="$(echo "${t}" | xargs)"
        [[ -z "${t}" ]] && continue
        if ! check_single_target "${t}" "${extra_args[@]}"; then
            failed_list+=("${t}")
        fi
    done

    if [[ ${#failed_list[@]} -gt 0 ]]; then
        local IFS=','
        echo "${failed_list[*]}"
        return 1
    fi
    return 0
}

pick_next_warp_endpoint() {
    detect_host_network
    local next_idx=$(( ${ENDPOINT_INDEX:-0} + 1 ))
    if [[ -n "${LOCAL_V4}" || -n "${HOST_V4}" ]]; then
        ENDPOINT_INDEX=$(( next_idx % ${#WARP_ENDPOINTS_V4[@]} ))
        NEXT_WARP_ENDPOINT="${WARP_ENDPOINTS_V4[${ENDPOINT_INDEX}]}"
    else
        ENDPOINT_INDEX=$(( next_idx % ${#WARP_ENDPOINTS_V6[@]} ))
        NEXT_WARP_ENDPOINT="${WARP_ENDPOINTS_V6[${ENDPOINT_INDEX}]}"
    fi
}

rotate_warp_ip() {
    local reregister="${1:-false}"
    NEXT_WARP_ENDPOINT=""
    pick_next_warp_endpoint
    local next_ep="${NEXT_WARP_ENDPOINT}"

    if [[ "${reregister}" == "true" && "${HAS_WARP_PLUS}" != "true" ]]; then
        watchdog_log "执行深度刷新：重新注册免费 WARP 账号并切换 Endpoint -> ${next_ep}"
        ensure_wgcf_profile true >/dev/null 2>&1 || {
            watchdog_log "重新注册 WARP 账号失败，回退为仅切换 Endpoint"
        }
    else
        watchdog_log "执行轻量刷新：轮换 Endpoint -> ${next_ep} 并重启服务"
    fi

    if [[ -f "${WIREPROXY_CONF}" ]] && systemctl is-enabled --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
        build_wireproxy_config "${next_ep}" >/dev/null 2>&1
        systemctl restart "${WIREPROXY_SERVICE}" 2>/dev/null || true
    fi
    if [[ -f "${WG_CONF}" && -n "${WG_MODE}" ]] && systemctl is-enabled --quiet "${WG_SERVICE}" 2>/dev/null; then
        build_wireguard_nic_config "${WG_MODE}" "${next_ep}" >/dev/null 2>&1
        systemctl restart "${WG_SERVICE}" 2>/dev/null || true
    fi
    save_settings
}

run_watchdog_once() {
    load_settings

    # 使用文件锁避免定时任务并发冲突
    exec 9>"${WATCHDOG_LOCK}"
    if ! flock -n 9; then
        watchdog_log "已有巡检任务正在运行，本次跳过。"
        return 0
    fi

    if ! get_active_probe_args; then
        watchdog_log "未检测到运行中的 WireProxy 或 WireGuard 服务，跳过巡检。"
        return 0
    fi

    local failed
    if failed="$(check_all_watchdog_targets "${PROBE_ARGS[@]}")"; then
        local ip_now
        ip_now="$(curl -fsSL --max-time 6 "${PROBE_ARGS[@]}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | awk -F= '$1=="ip"{print $2}' || true)"
        watchdog_log "巡检通过 [${PROBE_CHANNEL}] (目标: ${WATCHDOG_TARGETS} | 当前出口 IP: ${ip_now:-unknown})"
        return 0
    fi

    # 3 秒后复测一次，防止偶发网络抖动造成误判重启
    sleep 3
    if failed="$(check_all_watchdog_targets "${PROBE_ARGS[@]}")"; then
        watchdog_log "复测通过 [${PROBE_CHANNEL}]（初次为短暂网络抖动，无需换 IP）"
        return 0
    fi

    watchdog_log "检测到解锁异常 [${PROBE_CHANNEL}]，未通过项: ${failed}，开始自动更换 IP（最多尝试 ${WATCHDOG_MAX_RETRIES} 次）..."

    local attempt=1
    while (( attempt <= WATCHDOG_MAX_RETRIES )); do
        # 前 2 次仅轮换 Endpoint + 重启；第 3 次起（非 WARP+）重新注册新账号
        if (( attempt >= 3 )); then
            rotate_warp_ip true
        else
            rotate_warp_ip false
        fi

        sleep "${WATCHDOG_COOLDOWN}"
        get_active_probe_args || true

        if failed="$(check_all_watchdog_targets "${PROBE_ARGS[@]}")"; then
            local new_ip
            new_ip="$(curl -fsSL --max-time 6 "${PROBE_ARGS[@]}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | awk -F= '$1=="ip"{print $2}' || true)"
            watchdog_log "第 ${attempt}/${WATCHDOG_MAX_RETRIES} 次换 IP 成功！所有目标 (${WATCHDOG_TARGETS}) 已恢复解锁，新出口 IP: ${new_ip:-unknown}"
            return 0
        fi

        watchdog_log "第 ${attempt}/${WATCHDOG_MAX_RETRIES} 次尝试仍未全部解锁（未通过项: ${failed}）"
        attempt=$((attempt + 1))
    done

    watchdog_log "已达最大重试次数 (${WATCHDOG_MAX_RETRIES})，本轮结束，将在下个周期 (${WATCHDOG_INTERVAL}) 继续巡检。"
    return 1
}

install_watchdog_timer() {
    cat > "${WATCHDOG_UNIT}" <<EOF
[Unit]
Description=WARP Unlock Auto-Check and IP Rotation Watchdog
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${SELF_BIN} watchdog
EOF

    cat > "${WATCHDOG_TIMER_UNIT}" <<EOF
[Unit]
Description=Periodic WARP Unlock Check Timer (${WATCHDOG_INTERVAL})

[Timer]
OnBootSec=3m
OnUnitActiveSec=${WATCHDOG_INTERVAL}
AccuracySec=1m
Unit=${WATCHDOG_SERVICE}.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now "${WATCHDOG_SERVICE}.timer" >/dev/null 2>&1
}

disable_watchdog_timer() {
    if systemctl list-unit-files | grep -q "^${WATCHDOG_SERVICE}.timer"; then
        systemctl stop "${WATCHDOG_SERVICE}.timer" 2>/dev/null || true
        systemctl disable "${WATCHDOG_SERVICE}.timer" 2>/dev/null || true
    fi
    rm -f "${WATCHDOG_UNIT}" "${WATCHDOG_TIMER_UNIT}"
    systemctl daemon-reload
}

watchdog_manage_menu() {
    echo ""
    echo -e "${BOLD}=== 自动巡检 & 掉解锁自动换 IP (systemd timer) ===${NC}"
    if systemctl is-active --quiet "${WATCHDOG_SERVICE}.timer" 2>/dev/null; then
        echo -e "  当前状态 : ${GREEN}已开启${NC}（每 ${CYAN}${WATCHDOG_INTERVAL}${NC} 巡检一次）"
    else
        echo -e "  当前状态 : ${YELLOW}未开启${NC}"
    fi
    echo -e "  监控目标 : ${CYAN}${WATCHDOG_TARGETS}${NC}"
    echo -e "  单轮重试 : 最多 ${CYAN}${WATCHDOG_MAX_RETRIES}${NC} 次（前2次轮换Endpoint，第3次起自动换新免费账号）"
    echo ""
    echo "  1) 开启 / 重新配置自动巡检与自动换 IP"
    echo "  2) 立即手动执行一次自动巡检（掉解锁即换 IP）"
    echo "  3) 查看最近巡检与换 IP 日志"
    echo "  4) 关闭自动巡检定时器"
    echo "  0) 返回"
    read -rp "请选择 [0-4]: " w_choice

    case "${w_choice}" in
        1)
            echo ""
            echo "请选择需要监控的解锁目标（不建议加太多严风控平台以免频繁重启）："
            echo "  1) 核心全项：YouTube不送中 + ChatGPT + Gemini网页版 + Netflix非自制剧（推荐，默认）"
            echo "  2) 流媒体项：YouTube不送中 + Netflix非自制剧（适合香港节点本机 WARP）"
            echo "  3) AI 专项：ChatGPT + Gemini网页版（适合 JP/SG/US 异地 AI 接收端）"
            echo "  4) 宽松模式：YouTube不送中 + ChatGPT + Netflix自制剧"
            echo "  5) 自定义组合（可选值: youtube,chatgpt,gemini,netflix_full,netflix_orig,claude,disney）"
            read -rp "请选择 [默认 1]: " t_opt
            case "${t_opt:-1}" in
                1) WATCHDOG_TARGETS="youtube,chatgpt,gemini,netflix_full" ;;
                2) WATCHDOG_TARGETS="youtube,netflix_full" ;;
                3) WATCHDOG_TARGETS="chatgpt,gemini" ;;
                4) WATCHDOG_TARGETS="youtube,chatgpt,netflix_orig" ;;
                5)
                    read -rp "请输入逗号分隔的目标列表 [默认 ${WATCHDOG_TARGETS}]: " custom_t
                    [[ -n "${custom_t}" ]] && WATCHDOG_TARGETS="${custom_t}"
                    ;;
                *) log_err "无效选择"; return 1 ;;
            esac

            echo ""
            echo "请选择巡检间隔周期："
            echo "  1) 每 15 分钟 (15m)"
            echo "  2) 每 30 分钟 (30m，推荐)"
            echo "  3) 每 1 小时 (1h)"
            echo "  4) 每 2 小时 (2h)"
            read -rp "请选择 [默认 2]: " i_opt
            case "${i_opt:-2}" in
                1) WATCHDOG_INTERVAL="15m" ;;
                2) WATCHDOG_INTERVAL="30m" ;;
                3) WATCHDOG_INTERVAL="1h" ;;
                4) WATCHDOG_INTERVAL="2h" ;;
                *) log_err "无效选择"; return 1 ;;
            esac

            read -rp "单次掉解锁最多尝试换几次 IP [默认 ${WATCHDOG_MAX_RETRIES}]: " r_opt
            if [[ -n "${r_opt}" ]]; then
                if [[ "${r_opt}" =~ ^[0-9]+$ ]] && (( r_opt >= 1 && r_opt <= 15 )); then
                    WATCHDOG_MAX_RETRIES="${r_opt}"
                else
                    log_warn "次数超出 1-15 范围，保持默认 ${WATCHDOG_MAX_RETRIES}"
                fi
            fi

            save_settings
            install_watchdog_timer
            log_ok "自动巡检守护已开启！每 ${WATCHDOG_INTERVAL} 检测 [${WATCHDOG_TARGETS}]，掉解锁自动换 IP。"
            ;;
        2)
            log_info "正在执行单次巡检与自动修复..."
            run_watchdog_once
            ;;
        3)
            if [[ -f "${WATCHDOG_LOG}" ]]; then
                echo -e "${CYAN}--- 最近 30 条巡检日志 (${WATCHDOG_LOG}) ---${NC}"
                tail -n 30 "${WATCHDOG_LOG}"
            else
                log_info "暂无巡检日志文件。"
            fi
            echo ""
            systemctl list-timers "${WATCHDOG_SERVICE}.timer" --no-pager 2>/dev/null || true
            ;;
        4)
            disable_watchdog_timer
            log_ok "已关闭自动巡检定时器。"
            ;;
        0) return 0 ;;
        *) log_err "无效选择" ;;
    esac
}

# -------------------------- AI 异地分流端 & 接收端模块 ------------------------
install_singbox() {
    if [[ -x "${SINGBOX_BIN}" ]]; then
        return 0
    fi
    install_base_deps
    local ver url tmp_dir bin_found
    ver="$(get_github_latest_tag "SagerNet/sing-box" "${SINGBOX_FALLBACK_VER}")"
    url="https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${ARCH}.tar.gz"
    tmp_dir="$(mktemp -d)"
    log_info "正在下载 sing-box v${ver} (${ARCH}) 用于 AI 加密分流隧道..."
    if ! curl -fsSL --retry 3 --max-time 90 -o "${tmp_dir}/sing-box.tar.gz" "${url}"; then
        rm -rf "${tmp_dir}"
        log_err "下载 sing-box 失败: ${url}"
        return 1
    fi
    tar -xzf "${tmp_dir}/sing-box.tar.gz" -C "${tmp_dir}"
    bin_found="$(find "${tmp_dir}" -type f -name "sing-box" | head -n1)"
    if [[ -z "${bin_found}" ]]; then
        rm -rf "${tmp_dir}"
        log_err "解压 sing-box 失败，未找到可执行文件"
        return 1
    fi
    mv -f "${bin_found}" "${SINGBOX_BIN}"
    chmod +x "${SINGBOX_BIN}"
    rm -rf "${tmp_dir}"
    log_ok "sing-box 安装完成: ${SINGBOX_BIN}"
}

ensure_iptables() {
    if command -v iptables >/dev/null 2>&1; then
        return 0
    fi
    log_info "正在安装 iptables 用于接收端 IP 白名单..."
    case "${PKG_MGR}" in
        apt)
            apt-get update -y >/dev/null 2>&1
            apt-get install -y iptables >/dev/null 2>&1
            ;;
        dnf|yum)
            ${PKG_MGR} install -y iptables >/dev/null 2>&1
            ;;
    esac
    command -v iptables >/dev/null 2>&1
}

gen_random_password() {
    tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24 || echo "WarpAI$(date +%s)Key"
}

sanitize_ip() {
    local raw="$1"
    raw="$(echo "${raw}" | xargs)"
    raw="${raw#[}"
    raw="${raw%]}"
    echo "${raw}"
}

is_valid_ip_or_cidr() {
    local ip="$1"
    [[ "${ip}" =~ ^[0-9a-fA-F.:]+(/[0-9]{1,3})?$ ]] && [[ "${ip}" != *"|"* && "${ip}" != *'"'* ]]
}

# ---- 接收端（AI 落地端：如日本 / 新加坡 / 美国 VPS）----
clear_receiver_firewall() {
    if command -v iptables >/dev/null 2>&1; then
        while read -r rule_num; do
            [[ -n "${rule_num}" ]] && iptables -D INPUT "${rule_num}" 2>/dev/null || true
        done < <(iptables -L INPUT --line-numbers -n 2>/dev/null | awk -v c="${AI_RECV_FW_CHAIN}" '$2==c{print $1}' | sort -rn)
        iptables -F "${AI_RECV_FW_CHAIN}" 2>/dev/null || true
        iptables -X "${AI_RECV_FW_CHAIN}" 2>/dev/null || true
    fi

    if command -v ip6tables >/dev/null 2>&1; then
        while read -r rule_num; do
            [[ -n "${rule_num}" ]] && ip6tables -D INPUT "${rule_num}" 2>/dev/null || true
        done < <(ip6tables -L INPUT --line-numbers -n 2>/dev/null | awk -v c="${AI_RECV_FW_CHAIN6}" '$2==c{print $1}' | sort -rn)
        ip6tables -F "${AI_RECV_FW_CHAIN6}" 2>/dev/null || true
        ip6tables -X "${AI_RECV_FW_CHAIN6}" 2>/dev/null || true
    fi
}

apply_receiver_firewall() {
    load_settings
    clear_receiver_firewall

    if [[ "${AI_RECV_FW_ENABLED}" != "true" ]]; then
        return 0
    fi

    if ! ensure_iptables; then
        log_warn "系统缺少 iptables，跳过 IP 白名单防火墙配置（仅依赖加密密码鉴权）。"
        return 0
    fi

    mkdir -p "${WORK_DIR}"
    touch "${AI_RECV_ALLOWLIST}"

    # IPv4 独立白名单链
    iptables -N "${AI_RECV_FW_CHAIN}" 2>/dev/null || true
    iptables -F "${AI_RECV_FW_CHAIN}"
    iptables -A "${AI_RECV_FW_CHAIN}" -s 127.0.0.1/32 -j ACCEPT

    # IPv6 独立白名单链（若系统支持 ip6tables）
    local has_ip6="false"
    if command -v ip6tables >/dev/null 2>&1; then
        has_ip6="true"
        ip6tables -N "${AI_RECV_FW_CHAIN6}" 2>/dev/null || true
        ip6tables -F "${AI_RECV_FW_CHAIN6}"
        ip6tables -A "${AI_RECV_FW_CHAIN6}" -s ::1/128 -j ACCEPT
    fi

    local line ip_entry
    while IFS= read -r line; do
        [[ -z "${line}" || "${line}" =~ ^# ]] && continue
        ip_entry="${line%%|*}"
        ip_entry="$(sanitize_ip "${ip_entry}")"
        [[ -z "${ip_entry}" ]] && continue
        if [[ "${ip_entry}" == *:* ]]; then
            [[ "${has_ip6}" == "true" ]] && ip6tables -A "${AI_RECV_FW_CHAIN6}" -s "${ip_entry}" -j ACCEPT 2>/dev/null || true
        else
            iptables -A "${AI_RECV_FW_CHAIN}" -s "${ip_entry}" -j ACCEPT 2>/dev/null || true
        fi
    done < "${AI_RECV_ALLOWLIST}"

    iptables -A "${AI_RECV_FW_CHAIN}" -j DROP
    iptables -I INPUT 1 -p tcp --dport "${AI_RECV_PORT}" -j "${AI_RECV_FW_CHAIN}"
    iptables -I INPUT 1 -p udp --dport "${AI_RECV_PORT}" -j "${AI_RECV_FW_CHAIN}"

    if [[ "${has_ip6}" == "true" ]]; then
        ip6tables -A "${AI_RECV_FW_CHAIN6}" -j DROP
        ip6tables -I INPUT 1 -p tcp --dport "${AI_RECV_PORT}" -j "${AI_RECV_FW_CHAIN6}"
        ip6tables -I INPUT 1 -p udp --dport "${AI_RECV_PORT}" -j "${AI_RECV_FW_CHAIN6}"
    fi
}

build_ai_receiver_config() {
    mkdir -p "${WORK_DIR}"
    local outbound_block final_tag
    if [[ "${AI_RECV_EGRESS}" == "warp" ]]; then
        outbound_block=$(cat <<EOF
    {
      "type": "socks",
      "tag": "warp-out",
      "server": "127.0.0.1",
      "server_port": ${SOCKS_PORT},
      "version": "5"
    },
    {
      "type": "direct",
      "tag": "direct"
    }
EOF
)
        final_tag="warp-out"
    else
        outbound_block=$(cat <<'EOF'
    {
      "type": "direct",
      "tag": "direct"
    }
EOF
)
        final_tag="direct"
    fi

    cat > "${AI_RECV_CONF}" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "shadowsocks",
      "tag": "ai-ss-in",
      "listen": "::",
      "listen_port": ${AI_RECV_PORT},
      "method": "aes-256-gcm",
      "password": "${AI_RECV_PASS}"
    }
  ],
  "outbounds": [
${outbound_block}
  ],
  "route": {
    "final": "${final_tag}"
  }
}
EOF
    chmod 600 "${AI_RECV_CONF}"

    if [[ -x "${SINGBOX_BIN}" ]] && ! "${SINGBOX_BIN}" check -c "${AI_RECV_CONF}" >/dev/null 2>&1; then
        log_err "接收端配置校验失败，请检查 ${AI_RECV_CONF}"
        "${SINGBOX_BIN}" check -c "${AI_RECV_CONF}" || true
        return 1
    fi
}

install_ai_receiver_service() {
    cat > "${AI_RECV_UNIT}" <<EOF
[Unit]
Description=WARP Unlock AI Remote Receiver Service (sing-box)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=${SELF_BIN} receiver-fw-apply
ExecStart=${SINGBOX_BIN} run -c ${AI_RECV_CONF}
ExecStopPost=${SELF_BIN} receiver-fw-clear
Restart=on-failure
RestartSec=3s
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "${AI_RECV_SERVICE}" >/dev/null 2>&1
    systemctl restart "${AI_RECV_SERVICE}"
}

list_receiver_allowlist() {
    mkdir -p "${WORK_DIR}"
    touch "${AI_RECV_ALLOWLIST}"
    if [[ ! -s "${AI_RECV_ALLOWLIST}" ]]; then
        echo -e "  ${YELLOW}(当前白名单为空，若开启了白名单拦截，外部节点暂无法连入)${NC}"
        return 0
    fi
    local idx=1 line ip_part note_part
    while IFS= read -r line; do
        [[ -z "${line}" || "${line}" =~ ^# ]] && continue
        ip_part="${line%%|*}"
        note_part=""
        [[ "${line}" == *"|"* ]] && note_part="${line#*|}"
        if [[ -n "${note_part}" ]]; then
            echo -e "  ${CYAN}${idx})${NC} ${GREEN}${ip_part}${NC}  (${note_part})"
        else
            echo -e "  ${CYAN}${idx})${NC} ${GREEN}${ip_part}${NC}"
        fi
        idx=$((idx + 1))
    done < "${AI_RECV_ALLOWLIST}"
}

show_receiver_connection_info() {
    local pub_v4 pub_v6
    pub_v4="$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    pub_v6="$(curl -6 -fsSL --max-time 5 https://api6.ipify.org 2>/dev/null || true)"
    echo ""
    echo -e "${YELLOW}=== 接收端对接信息（复制到分流端添加接收端时填写）===${NC}"
    [[ -n "${pub_v4}" ]] && echo -e "  接收端 IPv4 : ${GREEN}${pub_v4}${NC}"
    [[ -n "${pub_v6}" ]] && echo -e "  接收端 IPv6 : ${GREEN}${pub_v6}${NC}"
    echo -e "  监听端口    : ${GREEN}${AI_RECV_PORT}${NC}"
    echo -e "  加密方式    : ${CYAN}aes-256-gcm${NC}"
    echo -e "  连接密码    : ${GREEN}${AI_RECV_PASS}${NC}"
    echo -e "  出口模式    : ${CYAN}${AI_RECV_EGRESS}${NC} (direct=本机直连 / warp=走本机WARP)"
    echo -e "  IP 白名单   : ${CYAN}${AI_RECV_FW_ENABLED}${NC}"
    echo -e "${YELLOW}====================================================${NC}"
}

setup_ai_receiver() {
    echo ""
    echo -e "${BOLD}=== 部署 / 重新配置 AI 异地接收端（运行在 JP / SG / US 落地机）===${NC}"
    install_singbox || return 1

    local old_port="${AI_RECV_PORT}"
    read -rp "请输入接收端公网监听端口 [默认 ${AI_RECV_PORT}]: " in_port
    if [[ -n "${in_port}" ]]; then
        if [[ ! "${in_port}" =~ ^[0-9]+$ ]] || (( in_port < 1024 || in_port > 65535 )); then
            log_err "无效端口号（1024-65535）。"
            return 1
        fi
        AI_RECV_PORT="${in_port}"
    fi

    [[ -z "${AI_RECV_PASS}" ]] && AI_RECV_PASS="$(gen_random_password)"
    read -rp "请输入加密连接密码 [回车使用当前/自动生成: ${AI_RECV_PASS}]: " in_pass
    if [[ -n "${in_pass}" ]]; then
        if [[ "${in_pass}" == *'"'* || "${in_pass}" == *"|"* || "${in_pass}" == *'\\'* ]]; then
            log_err "密码不能包含双引号、反斜杠或竖线。"
            return 1
        fi
        AI_RECV_PASS="${in_pass}"
    fi

    echo "请选择接收端的 AI 流量出口方式："
    echo "  1) 本机原生 IP 直连（推荐：本机 JP/SG/US IP 已解锁 AI 时选此项）"
    echo "  2) 走接收端本机 WARP WireProxy (127.0.0.1:${SOCKS_PORT})（机房 IP 被封时选此项）"
    read -rp "请选择 [默认 1]: " e_opt
    case "${e_opt:-1}" in
        1) AI_RECV_EGRESS="direct" ;;
        2)
            AI_RECV_EGRESS="warp"
            if ! systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null; then
                log_warn "提示：接收端本机 WireProxy 尚未运行，请记得在主菜单选 [1] 安装启动 WARP WireProxy。"
            fi
            ;;
        *) log_err "无效选择"; return 1 ;;
    esac

    save_settings
    build_ai_receiver_config || return 1
    [[ "${old_port}" != "${AI_RECV_PORT}" ]] && clear_receiver_firewall
    install_ai_receiver_service

    sleep 2
    if systemctl is-active --quiet "${AI_RECV_SERVICE}"; then
        log_ok "AI 异地接收端已启动并设为开机自启！"
        show_receiver_connection_info
        if [[ ! -s "${AI_RECV_ALLOWLIST}" && "${AI_RECV_FW_ENABLED}" == "true" ]]; then
            echo ""
            log_warn "当前启用了 IP 白名单保护且列表为空，请马上选 [2] 添加允许接入的分流端（香港节点）IP！"
        fi
    else
        log_err "AI 接收端启动失败，请检查日志: journalctl -u ${AI_RECV_SERVICE} -n 30 --no-pager"
        return 1
    fi
}

add_receiver_allow_ip() {
    mkdir -p "${WORK_DIR}"
    touch "${AI_RECV_ALLOWLIST}"
    echo ""
    echo -e "${BOLD}当前已允许的分流端 IP 白名单：${NC}"
    list_receiver_allowlist
    echo ""
    read -rp "请输入要放行的分流端公网 IP（支持单个 IP 或 CIDR，多个可用空格分隔）: " raw_ips
    [[ -z "${raw_ips}" ]] && { log_warn "未输入 IP，已取消。"; return 0; }
    read -rp "备注名称（可选，如 香港01）: " note
    note="${note//|/}"

    local added=0 ip_item clean_ip
    for ip_item in ${raw_ips}; do
        clean_ip="$(sanitize_ip "${ip_item}")"
        if ! is_valid_ip_or_cidr "${clean_ip}"; then
            log_warn "跳过非法 IP 格式: ${ip_item}"
            continue
        fi
        if grep -qE "^${clean_ip}(\||$)" "${AI_RECV_ALLOWLIST}"; then
            log_warn "IP 已存在于白名单中: ${clean_ip}"
            continue
        fi
        if [[ -n "${note}" ]]; then
            echo "${clean_ip}|${note}" >> "${AI_RECV_ALLOWLIST}"
        else
            echo "${clean_ip}" >> "${AI_RECV_ALLOWLIST}"
        fi
        log_ok "已添加白名单 IP: ${clean_ip}"
        added=$((added + 1))
    done

    if (( added > 0 )); then
        apply_receiver_firewall
        log_ok "防火墙白名单已实时刷新生效！"
    fi
}

delete_receiver_allow_ip() {
    mkdir -p "${WORK_DIR}"
    touch "${AI_RECV_ALLOWLIST}"
    echo ""
    echo -e "${BOLD}当前已允许的分流端 IP 白名单：${NC}"
    list_receiver_allowlist
    [[ ! -s "${AI_RECV_ALLOWLIST}" ]] && return 0

    echo ""
    read -rp "请输入要删除的编号或 IP 地址（输入 0 取消）: " del_target
    [[ -z "${del_target}" || "${del_target}" == "0" ]] && return 0

    local tmp_file
    tmp_file="$(mktemp)"
    local removed=0
    if [[ "${del_target}" =~ ^[0-9]+$ ]]; then
        local idx=1 line
        while IFS= read -r line; do
            [[ -z "${line}" || "${line}" =~ ^# ]] && continue
            if (( idx == del_target )); then
                log_ok "已删除白名单项: ${line}"
                removed=1
            else
                echo "${line}" >> "${tmp_file}"
            fi
            idx=$((idx + 1))
        done < "${AI_RECV_ALLOWLIST}"
    else
        del_target="$(sanitize_ip "${del_target}")"
        local line ip_part
        while IFS= read -r line; do
            [[ -z "${line}" || "${line}" =~ ^# ]] && continue
            ip_part="${line%%|*}"
            if [[ "${ip_part}" == "${del_target}" ]]; then
                log_ok "已删除白名单 IP: ${ip_part}"
                removed=1
            else
                echo "${line}" >> "${tmp_file}"
            fi
        done < "${AI_RECV_ALLOWLIST}"
    fi

    mv -f "${tmp_file}" "${AI_RECV_ALLOWLIST}"
    if (( removed == 1 )); then
        apply_receiver_firewall
        log_ok "防火墙白名单已实时刷新生效！"
    else
        log_warn "未找到匹配的编号或 IP。"
    fi
}

uninstall_ai_receiver() {
    clear_receiver_firewall
    if systemctl list-unit-files | grep -q "^${AI_RECV_SERVICE}.service"; then
        systemctl stop "${AI_RECV_SERVICE}" 2>/dev/null || true
        systemctl disable "${AI_RECV_SERVICE}" 2>/dev/null || true
    fi
    rm -f "${AI_RECV_UNIT}" "${AI_RECV_CONF}" "${AI_RECV_ALLOWLIST}"
    systemctl daemon-reload
    log_ok "AI 异地接收端已卸载（不影响本机 WARP 服务）。"
}

ai_receiver_menu() {
    while true; do
        load_settings
        local recv_st fw_cnt=0
        if systemctl is-active --quiet "${AI_RECV_SERVICE}" 2>/dev/null; then
            recv_st="${GREEN}运行中${NC} (端口: ${AI_RECV_PORT}, 出口: ${AI_RECV_EGRESS})"
        elif [[ -f "${AI_RECV_UNIT}" ]]; then
            recv_st="${YELLOW}已停止${NC}"
        else
            recv_st="${RED}未安装${NC}"
        fi
        [[ -f "${AI_RECV_ALLOWLIST}" ]] && fw_cnt="$(grep -cve '^\s*$\|^#' "${AI_RECV_ALLOWLIST}" 2>/dev/null || echo 0)"

        echo ""
        echo -e "${CYAN}----------------------------------------------------------------${NC}"
        echo -e "${BOLD}  AI 异地接收端管理（部署在日本 / 新加坡 / 美国落地机）${NC}"
        echo -e "  接收端状态 : ${recv_st}"
        echo -e "  白名单拦截 : ${CYAN}${AI_RECV_FW_ENABLED}${NC}（已授权分流端 IP 数: ${GREEN}${fw_cnt}${NC}）"
        echo -e "${CYAN}----------------------------------------------------------------${NC}"
        echo "  1) 安装 / 重新配置 AI 接收端（端口 / 密码 / 出口模式）"
        echo "  2) 增加允许接入的分流端 IP（白名单）"
        echo "  3) 删除已授权的分流端 IP（白名单）"
        echo "  4) 查看白名单列表与接收端对接信息（IP / 端口 / 密码）"
        echo "  5) 切换接收端出口模式（本机直连 <-> 本机 WARP）"
        echo "  6) 开启 / 关闭 IP 白名单防火墙拦截"
        echo "  7) 重启接收端 / 查看运行状态与日志"
        echo "  8) 卸载 AI 接收端（不影响本机 WARP）"
        echo "  0) 返回主菜单"
        read -rp "请选择 [0-8]: " r_opt

        case "${r_opt}" in
            1) setup_ai_receiver ;;
            2) add_receiver_allow_ip ;;
            3) delete_receiver_allow_ip ;;
            4)
                echo ""
                echo -e "${BOLD}已授权分流端 IP 白名单：${NC}"
                list_receiver_allowlist
                [[ -n "${AI_RECV_PASS}" ]] && show_receiver_connection_info
                ;;
            5)
                if [[ "${AI_RECV_EGRESS}" == "direct" ]]; then
                    AI_RECV_EGRESS="warp"
                else
                    AI_RECV_EGRESS="direct"
                fi
                save_settings
                if [[ -f "${AI_RECV_UNIT}" ]]; then
                    build_ai_receiver_config && systemctl restart "${AI_RECV_SERVICE}"
                    log_ok "已切换接收端出口模式为: ${AI_RECV_EGRESS}"
                else
                    log_info "已记录出口模式为 ${AI_RECV_EGRESS}，请先选 [1] 安装接收端。"
                fi
                ;;
            6)
                if [[ "${AI_RECV_FW_ENABLED}" == "true" ]]; then
                    AI_RECV_FW_ENABLED="false"
                    save_settings
                    clear_receiver_firewall
                    log_warn "已关闭 IP 白名单拦截（当前仅依赖加密密码鉴权）。"
                else
                    AI_RECV_FW_ENABLED="true"
                    save_settings
                    apply_receiver_firewall
                    log_ok "已开启 IP 白名单拦截并刷新防火墙规则。"
                fi
                ;;
            7)
                if [[ -f "${AI_RECV_UNIT}" ]]; then
                    systemctl restart "${AI_RECV_SERVICE}" && log_ok "AI 接收端已重启"
                    systemctl status "${AI_RECV_SERVICE}" --no-pager || true
                    echo ""
                    journalctl -u "${AI_RECV_SERVICE}" -n 15 --no-pager || true
                else
                    log_warn "尚未安装 AI 接收端。"
                fi
                ;;
            8)
                read -rp "确认卸载 AI 接收端？[y/N]: " yn
                [[ "${yn,,}" == "y" ]] && uninstall_ai_receiver
                ;;
            0) return 0 ;;
            *) log_err "无效选择" ;;
        esac
    done
}

# ---- 分流端（转发端：如香港 xboard-node 节点）----
list_forwarder_peers() {
    mkdir -p "${WORK_DIR}"
    touch "${AI_FWD_PEERS}"
    if [[ ! -s "${AI_FWD_PEERS}" ]]; then
        echo -e "  ${YELLOW}(尚未添加任何 AI 异地接收端)${NC}"
        return 0
    fi
    local idx=1 line p_name p_ip p_port p_pass mark
    while IFS='|' read -r p_name p_ip p_port p_pass; do
        [[ -z "${p_name}" || "${p_name}" =~ ^# ]] && continue
        mark=""
        if [[ "${AI_FWD_MODE}" == "auto" ]]; then
            mark=" ${CYAN}[自动容灾组]${NC}"
        elif [[ "${AI_FWD_ACTIVE}" == "${p_name}" ]]; then
            mark=" ${GREEN}[当前主用]${NC}"
        fi
        echo -e "  ${CYAN}${idx})${NC} ${BOLD}${p_name}${NC} -> ${GREEN}${p_ip}:${p_port}${NC}${mark}"
        idx=$((idx + 1))
    done < "${AI_FWD_PEERS}"
}

build_ai_forwarder_config() {
    mkdir -p "${WORK_DIR}"
    touch "${AI_FWD_PEERS}"

    local peer_names=() peer_ips=() peer_ports=() peer_passes=()
    local p_name p_ip p_port p_pass
    while IFS='|' read -r p_name p_ip p_port p_pass; do
        [[ -z "${p_name}" || "${p_name}" =~ ^# ]] && continue
        peer_names+=("${p_name}")
        peer_ips+=("${p_ip}")
        peer_ports+=("${p_port}")
        peer_passes+=("${p_pass}")
    done < "${AI_FWD_PEERS}"

    if [[ ${#peer_names[@]} -eq 0 ]]; then
        log_warn "接收端列表为空，无法生成分流端配置。"
        return 1
    fi

    # 校验当前主用是否存在，不存在则默认第一个
    local active_tag="peer-1"
    local found_active="false"
    local i
    for (( i=0; i<${#peer_names[@]}; i++ )); do
        if [[ "${peer_names[$i]}" == "${AI_FWD_ACTIVE}" ]]; then
            active_tag="peer-$((i + 1))"
            found_active="true"
            break
        fi
    done
    if [[ "${found_active}" == "false" ]]; then
        AI_FWD_ACTIVE="${peer_names[0]}"
        active_tag="peer-1"
    fi

    # 拼接 outbounds JSON
    local outbounds_json=""
    local tag_list_json=""
    for (( i=0; i<${#peer_names[@]}; i++ )); do
        local tag="peer-$((i + 1))"
        [[ -n "${outbounds_json}" ]] && outbounds_json+=","$'\n'
        [[ -n "${tag_list_json}" ]] && tag_list_json+=", "
        tag_list_json+="\"${tag}\""
        outbounds_json+=$(cat <<EOF
    {
      "type": "shadowsocks",
      "tag": "${tag}",
      "server": "${peer_ips[$i]}",
      "server_port": ${peer_ports[$i]},
      "method": "aes-256-gcm",
      "password": "${peer_passes[$i]}"
    }
EOF
)
    done

    local final_tag="${active_tag}"
    if [[ "${AI_FWD_MODE}" == "auto" && ${#peer_names[@]} -ge 2 ]]; then
        outbounds_json+=","$'\n'
        outbounds_json+=$(cat <<EOF
    {
      "type": "urltest",
      "tag": "ai-auto",
      "outbounds": [${tag_list_json}],
      "url": "https://www.gstatic.com/generate_204",
      "interval": "3m",
      "tolerance": 150
    }
EOF
)
        final_tag="ai-auto"
    fi

    cat > "${AI_FWD_CONF}" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "socks",
      "tag": "ai-socks-in",
      "listen": "127.0.0.1",
      "listen_port": ${AI_FWD_PORT}
    }
  ],
  "outbounds": [
${outbounds_json},
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "final": "${final_tag}"
  }
}
EOF
    chmod 600 "${AI_FWD_CONF}"

    if [[ -x "${SINGBOX_BIN}" ]] && ! "${SINGBOX_BIN}" check -c "${AI_FWD_CONF}" >/dev/null 2>&1; then
        log_err "分流端配置校验失败，请检查 ${AI_FWD_CONF}"
        "${SINGBOX_BIN}" check -c "${AI_FWD_CONF}" || true
        return 1
    fi
}

install_ai_forwarder_service() {
    cat > "${AI_FWD_UNIT}" <<EOF
[Unit]
Description=WARP Unlock AI Remote Forwarder Service (sing-box)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${SINGBOX_BIN} run -c ${AI_FWD_CONF}
Restart=on-failure
RestartSec=3s
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "${AI_FWD_SERVICE}" >/dev/null 2>&1
    systemctl restart "${AI_FWD_SERVICE}"
}

apply_and_reload_forwarder() {
    install_singbox || return 1
    if ! build_ai_forwarder_config; then
        if systemctl is-active --quiet "${AI_FWD_SERVICE}" 2>/dev/null; then
            systemctl stop "${AI_FWD_SERVICE}" 2>/dev/null || true
        fi
        return 1
    fi
    save_settings
    install_ai_forwarder_service
    generate_xboard_configs >/dev/null 2>&1
    sleep 2
    if systemctl is-active --quiet "${AI_FWD_SERVICE}"; then
        log_ok "AI 异地分流端已生效！本地监听: 127.0.0.1:${AI_FWD_PORT}"
    else
        log_err "AI 异地分流端启动失败，请查看: journalctl -u ${AI_FWD_SERVICE} -n 25 --no-pager"
        return 1
    fi
}

add_forwarder_peer() {
    mkdir -p "${WORK_DIR}"
    touch "${AI_FWD_PEERS}"
    echo ""
    echo -e "${BOLD}=== 增加 AI 异地接收端（如日本 / 新加坡 / 美国落地机）===${NC}"
    read -rp "请输入接收端公网 IP（支持 IPv4 或 IPv6）: " p_ip
    p_ip="$(sanitize_ip "${p_ip}")"
    if [[ -z "${p_ip}" ]] || ! is_valid_ip_or_cidr "${p_ip}" || [[ "${p_ip}" == *"/"* ]]; then
        log_err "无效的接收端 IP 地址。"
        return 1
    fi

    read -rp "请输入接收端监听端口 [默认 41000]: " p_port
    p_port="${p_port:-41000}"
    if [[ ! "${p_port}" =~ ^[0-9]+$ ]] || (( p_port < 1 || p_port > 65535 )); then
        log_err "无效端口。"
        return 1
    fi

    read -rp "请输入接收端连接密码: " p_pass
    if [[ -z "${p_pass}" || "${p_pass}" == *"|"* || "${p_pass}" == *'"'* || "${p_pass}" == *'\\'* ]]; then
        log_err "密码不能为空，且不能包含双引号、反斜杠或竖线。"
        return 1
    fi

    local default_name="AI-${p_ip}"
    read -rp "请输入该接收端备注名称（如 日本01 / 新加坡01）[默认 ${default_name}]: " p_name
    p_name="${p_name:-${default_name}}"
    p_name="${p_name//|/}"
    p_name="${p_name//\"/}"

    if grep -qE "^${p_name}\|" "${AI_FWD_PEERS}"; then
        log_warn "备注名称 '${p_name}' 已存在，将覆盖更新为新的 IP 与参数。"
        local tmp_f
        tmp_f="$(mktemp)"
        grep -vE "^${p_name}\|" "${AI_FWD_PEERS}" > "${tmp_f}" || true
        mv -f "${tmp_f}" "${AI_FWD_PEERS}"
    fi

    echo "${p_name}|${p_ip}|${p_port}|${p_pass}" >> "${AI_FWD_PEERS}"
    chmod 600 "${AI_FWD_PEERS}"

    # 自动把新加入的设为当前主用（若当前为 active 模式）
    if [[ "${AI_FWD_MODE}" != "auto" || -z "${AI_FWD_ACTIVE}" ]]; then
        AI_FWD_ACTIVE="${p_name}"
    fi

    log_ok "已保存接收端: ${p_name} (${p_ip}:${p_port})"
    apply_and_reload_forwarder
    echo ""
    log_info "正在测试异地 AI 通道连通性..."
    local trace loc ip_out
    trace="$(curl -fsSL --max-time 8 -x "socks5h://127.0.0.1:${AI_FWD_PORT}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
    if [[ -n "${trace}" ]]; then
        loc="$(echo "${trace}" | awk -F= '$1=="loc"{print $2}')"
        ip_out="$(echo "${trace}" | awk -F= '$1=="ip"{print $2}')"
        log_ok "异地 AI 通道连通成功！出口 IP=${ip_out}  地区=${loc}"
    else
        log_warn "暂未连通接收端，请确认：1) 接收端已启动；2) 接收端白名单已添加本机公网 IP；3) 云商安全组已放行端口 ${p_port}。"
    fi
}

delete_forwarder_peer() {
    mkdir -p "${WORK_DIR}"
    touch "${AI_FWD_PEERS}"
    echo ""
    echo -e "${BOLD}当前已配置的 AI 异地接收端：${NC}"
    list_forwarder_peers
    [[ ! -s "${AI_FWD_PEERS}" ]] && return 0

    echo ""
    read -rp "请输入要删除的编号或 IP 地址（输入 0 取消）: " del_target
    [[ -z "${del_target}" || "${del_target}" == "0" ]] && return 0

    local tmp_f
    tmp_f="$(mktemp)"
    local removed=0 idx=1 p_name p_ip p_port p_pass
    while IFS='|' read -r p_name p_ip p_port p_pass; do
        [[ -z "${p_name}" || "${p_name}" =~ ^# ]] && continue
        if [[ "${del_target}" =~ ^[0-9]+$ ]] && (( idx == del_target )); then
            log_ok "已删除接收端: ${p_name} (${p_ip}:${p_port})"
            removed=1
        elif [[ "${p_ip}" == "$(sanitize_ip "${del_target}")" || "${p_name}" == "${del_target}" ]]; then
            log_ok "已删除接收端: ${p_name} (${p_ip}:${p_port})"
            removed=1
        else
            echo "${p_name}|${p_ip}|${p_port}|${p_pass}" >> "${tmp_f}"
        fi
        idx=$((idx + 1))
    done < "${AI_FWD_PEERS}"

    mv -f "${tmp_f}" "${AI_FWD_PEERS}"
    chmod 600 "${AI_FWD_PEERS}"

    if (( removed == 1 )); then
        if [[ -s "${AI_FWD_PEERS}" ]]; then
            apply_and_reload_forwarder
        else
            systemctl stop "${AI_FWD_SERVICE}" 2>/dev/null || true
            AI_FWD_ACTIVE=""
            save_settings
            log_warn "接收端列表已清空，已暂停 AI 异地分流端服务。"
        fi
    else
        log_warn "未找到匹配的编号、名称或 IP。"
    fi
}

switch_forwarder_target() {
    mkdir -p "${WORK_DIR}"
    touch "${AI_FWD_PEERS}"
    if [[ ! -s "${AI_FWD_PEERS}" ]]; then
        log_warn "请先添加至少一个接收端。"
        return 0
    fi
    echo ""
    echo -e "${BOLD}当前接收端列表：${NC}"
    list_forwarder_peers
    echo ""
    echo "  输入对应编号：固定将 AI 分流到该接收端"
    echo "  输入 auto   ：开启多接收端自动测速与故障转移（2 个及以上接收端时生效）"
    echo "  输入 0      ：返回"
    read -rp "请选择: " sw_opt
    [[ -z "${sw_opt}" || "${sw_opt}" == "0" ]] && return 0

    if [[ "${sw_opt}" == "auto" ]]; then
        AI_FWD_MODE="auto"
        apply_and_reload_forwarder
        return 0
    fi

    if [[ "${sw_opt}" =~ ^[0-9]+$ ]]; then
        local idx=1 p_name p_ip p_port p_pass found=""
        while IFS='|' read -r p_name p_ip p_port p_pass; do
            [[ -z "${p_name}" || "${p_name}" =~ ^# ]] && continue
            if (( idx == sw_opt )); then
                found="${p_name}"
                break
            fi
            idx=$((idx + 1))
        done < "${AI_FWD_PEERS}"
        if [[ -n "${found}" ]]; then
            AI_FWD_MODE="active"
            AI_FWD_ACTIVE="${found}"
            apply_and_reload_forwarder
        else
            log_err "编号不存在。"
        fi
    else
        log_err "无效输入。"
    fi
}

uninstall_ai_forwarder() {
    if systemctl list-unit-files | grep -q "^${AI_FWD_SERVICE}.service"; then
        systemctl stop "${AI_FWD_SERVICE}" 2>/dev/null || true
        systemctl disable "${AI_FWD_SERVICE}" 2>/dev/null || true
    fi
    rm -f "${AI_FWD_UNIT}" "${AI_FWD_CONF}" "${AI_FWD_PEERS}"
    AI_FWD_ACTIVE=""
    save_settings
    systemctl daemon-reload
    log_ok "AI 异地分流端已卸载（不影响本机 WARP 服务）。"
}

ai_forwarder_menu() {
    while true; do
        load_settings
        local fwd_st target_desc
        if [[ "${AI_FWD_MODE}" == "auto" ]]; then
            target_desc="多接收端自动容灾"
        else
            target_desc="${AI_FWD_ACTIVE:-未指定}"
        fi
        if systemctl is-active --quiet "${AI_FWD_SERVICE}" 2>/dev/null; then
            fwd_st="${GREEN}运行中${NC} (127.0.0.1:${AI_FWD_PORT} -> ${target_desc})"
        elif [[ -f "${AI_FWD_UNIT}" ]]; then
            fwd_st="${YELLOW}已停止${NC}"
        else
            fwd_st="${RED}未安装${NC}"
        fi

        echo ""
        echo -e "${CYAN}----------------------------------------------------------------${NC}"
        echo -e "${BOLD}  AI 异地分流端管理（部署在香港等 xboard-node 节点机）${NC}"
        echo -e "  分流端状态 : ${fwd_st}"
        echo -e "  流媒体 WARP: ${CYAN}127.0.0.1:${SOCKS_PORT}${NC}（互不影响，独立运行）"
        echo -e "${CYAN}----------------------------------------------------------------${NC}"
        echo -e "${BOLD}已配置的接收端列表：${NC}"
        list_forwarder_peers
        echo ""
        echo "  1) 增加接收端 IP（输入接收端 IP / 端口 / 密码，自动生效）"
        echo "  2) 删除接收端 IP"
        echo "  3) 切换当前分流目标（指定接收端 / 多接收端自动故障转移）"
        echo "  4) 修改分流端本地 Socks5 监听端口（当前: ${AI_FWD_PORT}）"
        echo "  5) 检测异地 AI 通道解锁状态（ChatGPT / Sora / Gemini / Claude）"
        echo "  6) 查看 xboard-node 双通道分离配置（流媒体->${SOCKS_PORT}，AI->${AI_FWD_PORT}）"
        echo "  7) 重启分流端 / 查看运行状态与日志"
        echo "  8) 卸载 AI 分流端（不影响本机 WARP）"
        echo "  0) 返回主菜单"
        read -rp "请选择 [0-8]: " f_opt

        case "${f_opt}" in
            1) add_forwarder_peer ;;
            2) delete_forwarder_peer ;;
            3) switch_forwarder_target ;;
            4)
                read -rp "请输入新的分流端本地监听端口 [当前 ${AI_FWD_PORT}]: " np
                if [[ "${np}" =~ ^[0-9]+$ ]] && (( np >= 1024 && np <= 65535 )) && [[ "${np}" != "${SOCKS_PORT}" ]]; then
                    AI_FWD_PORT="${np}"
                    save_settings
                    [[ -s "${AI_FWD_PEERS}" ]] && apply_and_reload_forwarder
                else
                    log_err "无效端口，或与本机 WARP 端口 (${SOCKS_PORT}) 冲突。"
                fi
                ;;
            5)
                if ! systemctl is-active --quiet "${AI_FWD_SERVICE}" 2>/dev/null; then
                    log_warn "AI 分流端当前未运行，请先选 [1] 添加接收端。"
                else
                    run_unlock_check_target "异地 AI 分流通道 (127.0.0.1:${AI_FWD_PORT})" -x "socks5h://127.0.0.1:${AI_FWD_PORT}"
                fi
                ;;
            6) show_xboard_config_menu ;;
            7)
                if [[ -f "${AI_FWD_UNIT}" ]]; then
                    systemctl restart "${AI_FWD_SERVICE}" && log_ok "AI 分流端已重启"
                    systemctl status "${AI_FWD_SERVICE}" --no-pager || true
                    echo ""
                    journalctl -u "${AI_FWD_SERVICE}" -n 15 --no-pager || true
                else
                    log_warn "尚未安装 AI 分流端。"
                fi
                ;;
            8)
                read -rp "确认卸载 AI 分流端？[y/N]: " yn
                [[ "${yn,,}" == "y" ]] && uninstall_ai_forwarder
                ;;
            0) return 0 ;;
            *) log_err "无效选择" ;;
        esac
    done
}

uninstall_all() {
    echo ""
    log_warn "即将卸载所有组件（WireProxy、WireGuard 网卡、自动巡检定时器、AI 分流端与接收端）、配置和快捷命令。"
    read -rp "确认完全卸载？[y/N]: " confirm
    [[ "${confirm,,}" != "y" ]] && { log_info "已取消卸载。"; return 0; }

    disable_watchdog_timer
    clear_receiver_firewall

    for svc in "${WIREPROXY_SERVICE}" "${AI_FWD_SERVICE}" "${AI_RECV_SERVICE}"; do
        if systemctl list-unit-files | grep -q "^${svc}.service"; then
            systemctl stop "${svc}" 2>/dev/null || true
            systemctl disable "${svc}" 2>/dev/null || true
        fi
    done
    rm -f "${WIREPROXY_UNIT}" "${AI_FWD_UNIT}" "${AI_RECV_UNIT}"

    if [[ -f "${WG_CONF}" ]]; then
        systemctl stop "${WG_SERVICE}" 2>/dev/null || true
        systemctl disable "${WG_SERVICE}" 2>/dev/null || true
        rm -f "${WG_CONF}"
    fi

    systemctl daemon-reload
    rm -rf "${WORK_DIR}"
    rm -f "${WGCF_BIN}" "${WIREPROXY_BIN}" "${SINGBOX_BIN}" "${SELF_BIN}" "${WATCHDOG_LOG}" "${WATCHDOG_LOCK}"

    log_ok "已完整卸载 WARP 解锁管理脚本及所有关联服务。"
    exit 0
}

# -------------------------- 状态面板与主菜单 ----------------------------------
show_status_header() {
    local wp_status wg_status wd_status fwd_status recv_status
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

    if systemctl is-active --quiet "${WATCHDOG_SERVICE}.timer" 2>/dev/null; then
        wd_status="${GREEN}已开启${NC} (每 ${WATCHDOG_INTERVAL}, 目标: ${WATCHDOG_TARGETS})"
    else
        wd_status="${YELLOW}未开启${NC}"
    fi

    if systemctl is-active --quiet "${AI_FWD_SERVICE}" 2>/dev/null; then
        local t_show="${AI_FWD_ACTIVE:-auto}"
        [[ "${AI_FWD_MODE}" == "auto" ]] && t_show="自动容灾"
        fwd_status="${GREEN}运行中${NC} (127.0.0.1:${AI_FWD_PORT} -> ${t_show})"
    elif [[ -f "${AI_FWD_UNIT}" ]]; then
        fwd_status="${YELLOW}已停止${NC}"
    else
        fwd_status="${RED}未安装${NC}"
    fi

    if systemctl is-active --quiet "${AI_RECV_SERVICE}" 2>/dev/null; then
        local fw_cnt=0
        [[ -f "${AI_RECV_ALLOWLIST}" ]] && fw_cnt="$(grep -cve '^\s*$\|^#' "${AI_RECV_ALLOWLIST}" 2>/dev/null || echo 0)"
        recv_status="${GREEN}运行中${NC} (:${AI_RECV_PORT}, 出口:${AI_RECV_EGRESS}, 白名单:${fw_cnt}个IP)"
    elif [[ -f "${AI_RECV_UNIT}" ]]; then
        recv_status="${YELLOW}已停止${NC}"
    else
        recv_status="${RED}未安装${NC}"
    fi

    clear 2>/dev/null || true
    echo -e "${CYAN}================================================================${NC}"
    echo -e "${BOLD}   WARP 流媒体 & AI 异地解锁管理脚本 v${SCRIPT_VERSION} (适配 xboard-node)${NC}"
    echo -e "${CYAN}================================================================${NC}"
    echo -e "  WireProxy Socks5 : ${wp_status}"
    echo -e "  WireGuard 网卡   : ${wg_status}"
    echo -e "  自动巡检换 IP    : ${wd_status}"
    echo -e "  AI 异地分流端    : ${fwd_status}"
    echo -e "  AI 异地接收端    : ${recv_status}"
    echo -e "  快捷启动命令     : ${BOLD}warp-unlock${NC}"
    echo -e "${CYAN}----------------------------------------------------------------${NC}"
}

main_menu() {
    while true; do
        load_settings
        show_status_header
        echo -e "  ${BOLD}[本地 WARP 流媒体 / 基础解锁]${NC}"
        echo "  1. 安装 / 重装 WireProxy 本地 Socks5 模式（推荐，配合 xboard-node）"
        echo "  2. 安装 / 重装 WireGuard 网卡模式（仅 IPv6 / 仅 IPv4 / 双栈）"
        echo "  3. 查看 / 导出 xboard-node 分流配置（双通道分离 / Sing-box / Xray / YAML）"
        echo "  4. 检测流媒体 & AI 解锁状态（YouTube不送中 / GPT / Gemini网页版 / Netflix非自制剧）"
        echo "  5. systemd 服务与状态管理（启停 / 重启 / 日志 / 单独删除模式 1 或 2）"
        echo "  6. 刷新 WARP 连接 / 重新注册账号 / 绑定 WARP+ Key"
        echo "  7. 自动巡检 & 掉解锁自动换 IP（无人值守定时守护）"
        echo ""
        echo -e "  ${BOLD}[AI 异地解锁分流（流媒体留本地 + AI 转发到 JP/SG/US）]${NC}"
        echo "  8. AI 异地分流端管理（输入接收端 IP，增删/切换分流目标）"
        echo "  9. AI 异地接收端管理（落地机部署，增删允许接入的分流端 IP 白名单）"
        echo ""
        echo " 10. 完全卸载 WARP 及 AI 异地分流所有组件"
        echo "  0. 退出"
        echo -e "${CYAN}================================================================${NC}"
        read -rp "请输入选项 [0-10]: " choice

        case "${choice}" in
            1) setup_wireproxy_mode; pause_menu ;;
            2) setup_wireguard_mode; pause_menu ;;
            3) show_xboard_config_menu; pause_menu ;;
            4) unlock_check_menu; pause_menu ;;
            5) service_manage_menu; pause_menu ;;
            6) refresh_account_or_ip; pause_menu ;;
            7) watchdog_manage_menu; pause_menu ;;
            8) ai_forwarder_menu ;;
            9) ai_receiver_menu ;;
            10) uninstall_all ;;
            0) exit 0 ;;
            *) log_err "无效输入，请输入 0-10"; sleep 1 ;;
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
                run_unlock_check_target "本机 WARP WireProxy (127.0.0.1:${SOCKS_PORT})" -x "socks5h://127.0.0.1:${SOCKS_PORT}"
            fi
            if systemctl is-active --quiet "${AI_FWD_SERVICE}" 2>/dev/null; then
                run_unlock_check_target "异地 AI 分流通道 (127.0.0.1:${AI_FWD_PORT})" -x "socks5h://127.0.0.1:${AI_FWD_PORT}"
            fi
            run_unlock_check_target "本机/网卡 IPv4 出口" -4
            run_unlock_check_target "本机/网卡 IPv6 出口" -6
            ;;
        xboard)
            show_xboard_config_menu
            ;;
        watchdog)
            run_watchdog_once
            ;;
        forwarder)
            ai_forwarder_menu
            ;;
        receiver)
            ai_receiver_menu
            ;;
        receiver-fw-apply)
            apply_receiver_firewall
            ;;
        receiver-fw-clear)
            clear_receiver_firewall
            ;;
        restart)
            systemctl is-active --quiet "${WIREPROXY_SERVICE}" 2>/dev/null && systemctl restart "${WIREPROXY_SERVICE}" && log_ok "WireProxy 已重启"
            systemctl is-active --quiet "${WG_SERVICE}" 2>/dev/null && systemctl restart "${WG_SERVICE}" && log_ok "WireGuard 已重启"
            systemctl is-active --quiet "${AI_FWD_SERVICE}" 2>/dev/null && systemctl restart "${AI_FWD_SERVICE}" && log_ok "AI 分流端已重启"
            systemctl is-active --quiet "${AI_RECV_SERVICE}" 2>/dev/null && systemctl restart "${AI_RECV_SERVICE}" && log_ok "AI 接收端已重启"
            ;;
        uninstall)
            uninstall_all
            ;;
        *)
            echo "用法: warp-unlock [menu|status|check|xboard|watchdog|forwarder|receiver|restart|uninstall]"
            exit 1
            ;;
    esac
}

main "$@"
