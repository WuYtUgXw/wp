# WARP 流媒体 & AI 异地解锁一键管理脚本（适配 xboard-node）

专为 Linux VPS（Debian / Ubuntu / CentOS / Rocky / AlmaLinux / Fedora，支持 `amd64` / `arm64`）设计，解决**香港等不支持 AI 地区节点**的「本地流媒体 + 异地 AI」双通道解锁需求。

## 架构一览

```text
用户 -> 香港节点 (xboard-node)
          ├── 流媒体 (Netflix / Disney+ / TikTok ...)
          │      └──► 127.0.0.1:40000 (本机 WARP WireProxy -> 香港本地出口)
          └── AI (ChatGPT / Sora / Gemini / Claude ...)
                 └──► 127.0.0.1:40001 (AI 异地分流端 -> 加密隧道)
                                             └──► 日本/新加坡/美国 接收端 (:41000, IP 白名单保护)
                                                     └──► 落地机原生 IP 或 落地机本机 WARP 出口
```

## 核心功能

- **本地 WARP 双模式（不影响原有功能）**：
  - **WireProxy 本地 Socks5 模式（推荐）**：默认监听 `127.0.0.1:40000`，纯用户态不改宿主机路由。
  - **WireGuard 网卡模式**：支持仅 IPv6 / 仅 IPv4 / 双栈，带本机回包防断连策略路由。
  - **无人值守自动巡检换 IP（systemd timer）**：定时检测解锁状态，掉解锁自动轮换 Endpoint / 重注册换 IP。
- **AI 异地解锁（分流端 + 接收端）**：
  - **接收端（部署在日本 / 新加坡 / 美国落地机）**：基于 `sing-box` 提供加密隧道（`aes-256-gcm`），自带独立 `iptables` IP 白名单，可随时**增加/删除允许接入的分流端 IP**，出口支持「本机直连」或「走本机 WARP」。
  - **分流端（部署在香港等 `xboard-node` 节点机）**：在本地提供 `127.0.0.1:40001` Socks5 入口，支持随时**增加/删除接收端 IP**、**手动切换主用接收端**或**多接收端自动故障转移**——切换接收端时 **无需修改 Xboard 面板或 `xboard-node` 配置**。
- **一键导出 `xboard-node` 双通道配置**：同时生成 Sing-box JSON、Xray-core JSON 与 `xboard-node` 后端本地 `config.yml` YAML 片段。

## 快速安装 / 更新

```bash
sudo curl -fsSL https://raw.githubusercontent.com/WuYtUgXw/wp/main/warp-unlock.sh -o /usr/local/bin/warp-unlock && sudo chmod +x /usr/local/bin/warp-unlock && sudo warp-unlock
```

快捷命令：
```bash
warp-unlock           # 打开交互式主菜单
warp-unlock forwarder # 直接进入 AI 异地分流端管理
warp-unlock receiver  # 直接进入 AI 异地接收端管理
warp-unlock check     # 一键检测本地 WARP + 异地 AI 通道解锁状态
warp-unlock xboard    # 导出 xboard-node 双通道 / 单通道分流配置
warp-unlock watchdog  # 手动触发一次 WARP 自动巡检
warp-unlock status    # 查看所有服务状态
```

## 三步配置「香港本地流媒体 + 异地 AI」

### 第一步：在日本 / 新加坡 / 美国落地机配置「接收端」
1. 运行 `sudo warp-unlock`，选 **[9] AI 异地接收端管理** → 选 **[1]** 安装接收端（记下显示的 **接收端 IP、端口、连接密码**；如果这台落地机本身机房 IP 也被 OpenAI 封锁，可先在主菜单选 **[1]** 安装当地 WARP，接收端出口选「走本机 WARP」）。
2. 在接收端菜单选 **[2] 增加允许接入的分流端 IP**，把你的香港 01 / 02 / 03 / 04 节点的公网 IP 填进去（后续可随时增删）。
3. 确保云服务商安全组已放行接收端端口（默认 `41000` TCP+UDP）。

### 第二步：在香港节点配置「分流端」
1. 保持原有 **[1] WireProxy 本地 Socks5 (`127.0.0.1:40000`)** 不动（继续负责本地流媒体解锁）。
2. 选 **[8] AI 异地分流端管理** → 选 **[1] 增加接收端 IP**，输入第一步记下的接收端 IP、端口、密码（可添加多个接收端，并随时增删、切换主用或开启 `auto` 自动容灾）。
3. 选 **[5]** 测试异地 AI 通道，确认出口地区为 `JP/SG/US` 且 ChatGPT / Sora / Gemini / Claude 正常解锁。

### 第三步：配置 `xboard-node` 双通道分流
1. 在香港节点菜单选 **[3] 查看 / 导出 xboard-node 分流配置**。
2. 根据你是在 Xboard 面板配置还是在后端本地 `config.yml` 配置，选择对应的 **双通道分离配置**（Sing-box JSON / Xray JSON / `config.yml` YAML），复制粘贴并重启 `xboard-node`（`xbctl service restart`）。
3. 以后更换或增删 AI 接收端 IP，只需在香港节点执行 `sudo warp-unlock forwarder` 修改即可，**面板和 `xboard-node` 配置无需再动**。
