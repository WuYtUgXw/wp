# WARP 流媒体 & AI 解锁一键安装管理脚本（适配 xboard-node）

专为 Linux VPS（Debian / Ubuntu / CentOS / Rocky / AlmaLinux / Fedora，支持 `amd64` / `arm64`）设计的一键 WARP 部署与管理工具。

## 主要功能

- **双运行模式**（交互式菜单自由选择，也可按需单独使用）：
  - **WireProxy 本地 Socks5 模式（推荐）**：纯用户态运行，在 `127.0.0.1:40000`（端口可自定义）提供 Socks5 代理，不改动宿主机路由表，不会断 SSH，直接对接 `xboard-node`。
  - **WireGuard 网卡模式**：支持仅接管 IPv6、仅接管 IPv4 或双栈接管，自动添加本机公网 IP 回包策略路由（防止接管 IPv4 时 SSH 断连）。
- **内置流媒体 & AI 解锁检测**：一键检测 ChatGPT、Claude、Gemini、Netflix（区分完整解锁与仅自制剧）、Disney+，并支持调用社区完整版 `check.unlock.media`。
- **自动导出 `xboard-node` 分流配置**：同时生成 **Sing-box** 和 **Xray-core** 双内核的 `Custom Outbounds` 与 `Custom Routes` JSON，直接复制到 Xboard 面板节点高级设置即可生效。
- **systemd 全生命周期管理**：自动配置开机自启、启停/重启、日志查看、更换 WARP 账号/绑定 WARP+ Key、一键干净卸载。

## 快速使用

1. 将 [warp-unlock.sh](file:///Users/erma/.gemini/antigravity/scratch/warp-unlock/warp-unlock.sh) 上传到你的 VPS（例如 `/root/warp-unlock.sh`），然后执行：

```bash
chmod +x /root/warp-unlock.sh
sudo bash /root/warp-unlock.sh
```

2. 首次运行后脚本会自动安装快捷命令，后续在任意目录输入以下指令即可唤出菜单或执行快捷操作：

```bash
warp-unlock          # 打开交互式管理菜单
warp-unlock status   # 查看服务状态与当前出口 IP
warp-unlock check    # 一键检测流媒体 & AI 解锁状态
warp-unlock xboard   # 查看 xboard-node 分流配置
warp-unlock restart  # 重启已启用的 WARP 服务
warp-unlock uninstall # 完全卸载
```

## 搭配 xboard-node 推荐步骤

1. 在菜单选择 **[1] 安装 WireProxy 本地 Socks5 模式**（默认 `127.0.0.1:40000`）。
2. 在菜单选择 **[4] 检测流媒体 & AI 解锁状态**，确认 WireProxy 通道已显示 `WARP=on` 且目标平台已解锁（若遇到个别被风控的 IP，可选 **[6]** 刷新连接或重新注册账号）。
3. 在菜单选择 **[3] 查看 / 导出 xboard-node 分流配置**，根据你的 `xboard-node` 所用内核（Sing-box 或 Xray-core），将生成的 JSON 分别粘贴到 Xboard 面板对应节点的 **自定义出站（Custom Outbounds）** 和 **自定义路由（Custom Routes）** 中，保存并重载节点即可。
