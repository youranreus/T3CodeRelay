# T3CodeRelay

> **零官方中继、零手机端 VPN、本机零公网端口** —— 基于 **自建 VPS + SSH 反向隧道 + Caddy/Nginx + macOS `launchd`** 的 [T3 Code](https://github.com/pingdotgg/t3code) 私有远程访问解决方案。

[![Shell](https://img.shields.io/badge/Shell-Bash%203.2%2B-4EAA25?logo=gnubash&logoColor=white)](#)
[![Platform](https://img.shields.io/badge/Platform-macOS%20%2B%20Linux%20VPS-blue)](#)
[![Zero Deps](https://img.shields.io/badge/Dependencies-Zero-brightgreen)](#)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

---

## 为什么需要 T3CodeRelay？

当你希望用手机或异地电脑远程控制本地 Mac 上运行的 **T3 Code** 及其 AI Coding Agent 时，通常有四种路径：

| 方案 | 流量完全自主可控 | 手机免装 VPN | 无需自建复杂组件 | 端口零公网暴露（本机） | 适用场景 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| 官方 T3 Connect | ❌ 经官方控制面 | ✅ | ✅ | ✅ | 开箱即用，不介意官方中继 |
| Tailscale 直连 | ✅ 私有网直连 | ❌ 需常开 Tailscale | ✅ | ✅ | 已有成熟 Tailnet 组网 |
| VPS + FRP + 反代 | ✅ | ✅ | ⚠️ 需维护 frps/frpc | ✅ | 已有 FRP 基础设施 |
| **T3CodeRelay（本方案）** | **✅ 全链路私有** | **✅ 443 直连** | **✅ 仅原生 SSH + 反代** | **✅ 仅监听 127.0.0.1** | **有一台普通 VPS + 域名，追求极简稳健** |

**T3CodeRelay** 将这套生产级架构沉淀为**双端独立单文件脚本**与**配套 Agent Skill**：
* **零外部运行时依赖**：纯 Bash（兼容 macOS 自带 Bash 3.2+ 与主流 Linux），VPS 端甚至无需 `git clone`，`curl` 单文件即可执行。
* **默认安全加固**：VPS 端自动创建受限 SSH 隧道用户（禁止交互式 Shell、仅允许反向转发到指定回环端口），并在重载 `sshd` 前强制执行 `sshd -t` 校验与失败回滚。
* **专治 SSH 隧道顽疾**：自动配置 `ClientAliveInterval 15` / `ClientAliveCountMax 3`，45 秒内清理断网僵尸连接，彻底缓解 `remote port forwarding failed` 端口残留问题。
* **开箱即用的日常体验**：内置 `pair` 公网链接自动改写、`doctor` 五段式端到端诊断、`telemetry-off` 遥测禁用、以及多机共用一台 VPS 的 **Multi-Profile** 支持。

---

## 整体架构

```text
手机 / 远程客户端（T3 Code App / Web / Desktop）
   │
   │  HTTPS / WSS (443)
   ▼
[可选] Cloudflare DNS（建议灰云直连，避免免费版空闲断流）
   │
   ▼
VPS 入口面：Caddy（自动 HTTPS）或 Nginx（支持 WebSocket 长连接）
   │  reverse_proxy -> 127.0.0.1:13773（不对外网开放）
   ▼
VPS 隧道落点：sshd（受限用户 t3tunnel + ClientAlive 保活）
   ▲
   │  SSH 反向隧道（ed25519 专用密钥，-NT -R 127.0.0.1:13773:127.0.0.1:3773）
   │
本地 Mac：launchd 常驻服务（RunAtLoad + KeepAlive 断线自拉起）
   │
   ▼
本地 Mac：T3 Code 后端（仅监听 127.0.0.1:3773，不对局域网/公网暴露）
```

---

## 仓库结构

```text
T3CodeRelay/
├── vps/
│   └── t3code-relay-vps.sh      # VPS 端独立单文件配置与管理脚本
├── mac/
│   └── t3code-relay.sh          # macOS 端独立单文件配置、常驻、配对与诊断脚本
├── skills/
│   └── t3code-relay/            # 配套 Agent Skill（Codex / Antigravity / Claude Code）
│       ├── SKILL.md
│       └── agents/openai.yaml
├── tests/
│   └── run_tests.sh             # 本地离线自动化验证套件
├── LICENSE
└── README.md
```

---

## 前置条件

1. **一台带公网 IP 的 Linux VPS**（推荐 Ubuntu / Debian，具备 `sudo` 权限，安全组放行 `80`、`443` 和 SSH 端口）。
2. **一个自定义域名**（如 `t3.example.com`），并已将 `A` 记录解析到你的 VPS 公网 IP。
3. **本地 macOS 电脑**：已安装 T3 Code（基于 2026 年底遥测修复历史，建议从 **`v0.1.14` 及以上版本**开始使用）。

---

## 快速开始（3 分钟跑通）

### 第 1 步：在 VPS 上部署入口与受限隧道账号

你可以直接下载单文件脚本运行，无需在 VPS 上克隆仓库：

```bash
curl -fsSLO https://raw.githubusercontent.com/youranreus/T3CodeRelay/master/vps/t3code-relay-vps.sh
chmod +x t3code-relay-vps.sh

# 启动交互式配置向导（默认 Caddy 自动 HTTPS + 受限用户 t3tunnel + 端口 13773）
sudo ./t3code-relay-vps.sh setup
```

> 也可以完全非交互式运行：
> ```bash
> sudo ./t3code-relay-vps.sh setup \
>   --domain t3.example.com \
>   --proxy caddy \
>   --remote-port 13773 \
>   --non-interactive
> ```

执行完毕后，脚本会输出端口放行提醒，并给出下一阶段在 Mac 端可直接复制运行的命令。

---

### 第 2 步：在本地 Mac 上配置密钥与 `launchd` 常驻隧道

克隆本仓库（或直接下载 `mac/t3code-relay.sh`）：

```bash
git clone https://github.com/youranreus/T3CodeRelay.git
cd T3CodeRelay
chmod +x mac/t3code-relay.sh

# 可选：安装全局命令 t3code-relay 到 ~/.local/bin
./mac/t3code-relay.sh install-cli

# 运行交互式配置向导
t3code-relay setup
```

在 `setup` 过程中，脚本会自动完成：
1. 生成该 Profile 专用的无密码 `ed25519` SSH 密钥（`~/.ssh/id_ed25519_t3code_relay_default`）。
2. 打印 VPS 公钥授权命令（也可输入 VPS 管理员 SSH 地址如 `ubuntu@1.2.3.4` 自动推送）：
   ```bash
   # 在 VPS 上运行以授权该 Mac 公钥
   sudo ./t3code-relay-vps.sh add-key --name default --pubkey "ssh-ed25519 AAAA..."
   ```
3. 执行 **SSH 反向隧道预检**，验证认证与远端端口映射无误。
4. 写入并加载 `~/Library/LaunchAgents/local.t3code-relay.default.plist`（开机自启 + 断线自动重连）。

---

### 第 3 步：生成公网配对链接并连接手机

确保本地 T3 Code 桌面端已打开（或运行 `t3 serve --host 127.0.0.1 --port 3773`），然后执行：

```bash
t3code-relay pair
```

该命令会自动调用 `t3 pair`，并将输出中的 `http://127.0.0.1:3773` **自动替换为你的公网 `https://t3.example.com`**。  
在手机或远程客户端的 **「添加环境 → 远程连接」** 中粘贴该配对 URL（或分别填入主机 `https://t3.example.com` 与 5 分钟内有效的配对码）即可完成连接。

---

### 第 4 步（可选）：关闭 T3 Code 遥测与诊断上报

如果你希望彻底禁用 T3 Code 的默认产品遥测与 OpenTelemetry 追踪，一键幂等写入 `~/.zshrc`：

```bash
t3code-relay telemetry-off
source ~/.zshrc
# 若 T3 Code 桌面端正在运行，请按 Cmd+Q 彻底退出后重新打开生效
```

写入的环境变量如下：
* `DO_NOT_TRACK=1`
* `T3CODE_TELEMETRY_ENABLED=false`
* `T3CODE_OTEL_SDK_DISABLED=true`

---

## 进阶用法

### 1. 多台 Mac 共用一台 VPS（Multi-Profile）

双端所有命令均支持 `--name <profile>`（默认 `default`），配置文件、反代站点、`PermitListen` 端口与 `LaunchAgent` 完全隔离。

例如新增一台公司 Mac（Profile 命名为 `work`，使用 `13774` 端口与 `t3-work.example.com`）：

```bash
# VPS 端新增 work Profile（复用同一个受限用户 t3tunnel，自动追加 PermitListen 127.0.0.1:13774）
sudo ./t3code-relay-vps.sh setup \
  --name work \
  --domain t3-work.example.com \
  --remote-port 13774

# 公司 Mac 端配置 work Profile
t3code-relay setup \
  --name work \
  --vps-host <VPS_IP> \
  --vps-user t3tunnel \
  --remote-port 13774 \
  --domain t3-work.example.com

# 配对与诊断指定 Profile
t3code-relay pair --name work
t3code-relay doctor --name work
```

### 2. 使用 Nginx 或自定义 TLS 证书（如 Cloudflare Origin 证书）

```bash
# 使用 Caddy + Cloudflare Origin 证书
sudo ./t3code-relay-vps.sh setup \
  --domain t3.example.com \
  --proxy caddy \
  --tls-cert /etc/caddy/example.com.pem \
  --tls-key /etc/caddy/example.com.key

# 使用 Nginx（内置 WebSocket 升级头与 3600s 长连接超时）
sudo ./t3code-relay-vps.sh setup \
  --domain t3.example.com \
  --proxy nginx
```

### 3. 配套 Agent Skill（AI 助手一键协作）

本仓库在 [`skills/t3code-relay/`](skills/t3code-relay/SKILL.md) 内置了标准的 Agent Skill，可安装到你的 AI 编程助手（Antigravity / Codex / Claude Code 等），之后直接用自然语言让 AI 帮你部署、加机、配对或排查断连问题：

```bash
# 复制或软链到你的全局 skills 目录（以 ~/.agents/skills 为例）
mkdir -p ~/.agents/skills
ln -s "$(pwd)/skills/t3code-relay" ~/.agents/skills/t3code-relay
```

---

## 常用命令速查

### Mac 端（`t3code-relay` / `./mac/t3code-relay.sh`）

| 命令 | 说明 |
| :--- | :--- |
| `t3code-relay setup [--name <p>]` | 交互式或参数化配置隧道与 `launchd` |
| `t3code-relay doctor [--name <p>]` | 五段式端到端链路自检（本地后端→密钥→launchd→隧道→公网 HTTPS） |
| `t3code-relay pair [--name <p>]` | 调用 `t3 pair` 并自动改写为公网 HTTPS 配对链接 |
| `t3code-relay status [--name <p>]` | 查看配置、`launchd` 状态与本地端口监听 |
| `t3code-relay logs [-f] [--name <p>]` | 查看或实时追踪隧道日志 |
| `t3code-relay start \| stop \| restart [--name <p>]` | 启动 / 停止 / 重启常驻隧道 |
| `t3code-relay list` | 列出所有已配置 Profile |
| `t3code-relay telemetry-off` | 幂等写入 T3 Code 遥测禁用环境变量到 `~/.zshrc` |
| `t3code-relay uninstall [--name <p>] [--remove-key]` | 卸载 Profile（可选一并删除专用密钥对） |

### VPS 端（`sudo ./t3code-relay-vps.sh`）

| 命令 | 说明 |
| :--- | :--- |
| `setup [--name <p>]` | 配置受限隧道用户、`sshd` 保活与 Caddy/Nginx 反代 |
| `add-key --name <p> --pubkey "<key>"` | 为指定 Profile 授权 Mac SSH 公钥 |
| `status [--name <p>]` | 查看配置、公钥数、反代状态与 `127.0.0.1:<port>` 监听状态 |
| `list` | 列出所有已配置 Profile |
| `uninstall --name <p> [--remove-user]` | 清理站点、配置与 `sshd` 规则（无复用时可选删用户） |

---

## 安全模型

1. **Mac 零公网监听**：T3 Code 仅监听在 `127.0.0.1:3773`，不向局域网或公网开放任何端口。
2. **VPS 最小权限隧道账号**：默认创建的 `t3tunnel` 用户无密码、无交互式 Shell（`nologin`），并在 `/etc/ssh/sshd_config.d/99-t3code-relay.conf` 中通过 `Match User` 强制锁定 `AllowTcpForwarding remote`、`GatewayPorts no`、`X11Forwarding no`、`PermitTTY no`、`PermitOpen none` 及精确的 `PermitListen 127.0.0.1:<port>`。
3. **回环隔离**：隧道落点仅绑定 VPS `127.0.0.1:13773`，外部流量必须经过 443 端口的 TLS 终结与反代，无法绕过 HTTPS 直连。
4. **应用层动态鉴权**：T3 Code 采用 `t3 pair` 一次性配对码（约 5 分钟过期），平时不执行 `t3 pair` 时，即使域名被扫描也无法配对接入。
5. **注意不要套用 HTTP Basic Auth**：切勿在 Caddy/Nginx 层给该域名加 HTTP Basic Auth，否则会导致移动端 App 握手或 WebSocket 鉴权失败。

---

## 排障与 FAQ

### 1. 先跑一键诊断
```bash
t3code-relay doctor
```
它会依次检查：本地 `3773` 监听 → SSH 密钥权限 → `launchd` 服务 → SSH 隧道进程 → 公网 HTTPS 返回码，并直接给出修复建议。

### 2. 公网访问返回 `502 Bad Gateway`
说明 VPS 的 Caddy/Nginx 已正常工作，但后端未接通。请依次检查：
* Mac 本地 T3 Code 是否在运行：`lsof -nP -iTCP:3773 -sTCP:LISTEN`
* Mac 隧道日志是否有报错：`t3code-relay logs`
* VPS 回环端口是否已监听：`sudo ./t3code-relay-vps.sh status`

### 3. 日志出现 `remote port forwarding failed`
通常是 Mac 断网重连时，VPS 上旧 SSH 进程尚未释放端口。确认 VPS 端 `/etc/ssh/sshd_config.d/99-t3code-relay.conf` 已生效（约 45 秒内自动踢掉死连接），`launchd` 的 `ThrottleInterval` 会在 10 秒后自动拉起恢复。

### 4. 套了 Cloudflare 代理后 Agent 长对话频繁断连
Cloudflare 免费版橙色云朵代理对空闲连接约有 **100 秒超时**。如实测出现断流，将该子域名切换为 **仅 DNS（灰云）** 直连 VPS 的 Caddy/Nginx 即可解决。

### 5. Mac 合盖后远程连不上
macOS 休眠会暂停网络并断开 SSH 隧道。需要远程期间，建议在系统设置中开启「插电时防止自动休眠」，或在终端临时运行 `caffeinate -s`。

### 6. 本地同时开了桌面端和 `t3 serve` 导致端口顺延
T3 Code 桌面端自带本地后端并默认占用 `3773`。若重复启动 `t3 serve` 可能导致端口顺延到其他端口，使隧道指空。运行 `lsof -nP -iTCP:3773 -sTCP:LISTEN` 确认即可，无需重复启动。

---

## 本地测试

仓库内置了离线自动化测试脚本（在临时目录中演练配置生成、Multi-Profile 隔离、端口冲突校验、plist 语法校验、`pair` 域名改写与 `telemetry-off` 幂等性，不会修改你的真实系统配置）：

```bash
bash tests/run_tests.sh
```

---

## License

[MIT](LICENSE)
