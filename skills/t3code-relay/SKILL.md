---
name: t3code-relay
description: 部署、管理、配对与排障 T3CodeRelay（基于自建 VPS + SSH 反向隧道 + Caddy/Nginx 反代 + macOS launchd 常驻的 T3 Code 私有远程访问方案），以及配置 T3 Code 遥测禁用环境变量。适用于用户需要搭建或排查 T3 Code 手机/远程直连、新增多机 Profile、生成公网配对链接或关闭遥测时使用；不适用于官方 T3 Connect 云中继或 Tailscale 组网。
metadata:
  short-description: 配置与排障 T3CodeRelay 自建远程访问链路
---

# T3CodeRelay

使用本仓库提供的双端独立脚本，帮助用户完成 **本地 Mac（`127.0.0.1:3773`）→ SSH 反向隧道（`launchd` 常驻）→ VPS（`127.0.0.1:13773`）→ Caddy/Nginx 443 反代 → 手机/远程客户端** 的私有远程访问部署、配对与排障。

## 核心约束（不可违背）

1. **先确认再变更**：在执行 VPS 端配置、SSH 公钥写入、macOS `launchd` 安装或 `~/.zshrc` 修改前，先向用户确认目标 VPS 地址、域名、反代类型（Caddy/Nginx）与 Profile 名称。
2. **禁止对外暴露隧道端口**：VPS 端隧道落点（默认 `13773`）必须只绑定 `127.0.0.1`，绝不要放行该端口的公网防火墙规则；也不要自动修改 VPS 防火墙以免误锁 SSH。
3. **禁止套用 HTTP Basic Auth**：不要在 Caddy/Nginx 反代层加 HTTP Basic Auth，否则会破坏 T3 Code 移动端握手与 WebSocket 鉴权（T3 Code 本身采用 5 分钟过期的一次性 `t3 pair` 配对码鉴权）。
4. **保护 VPS SSH 可用性**：任何 `sshd_config.d` 修改都由 `vps/t3code-relay-vps.sh` 在 reload 前通过 `sshd -t` 校验并支持失败自动回滚，不要绕过校验直接重启 `sshd`。

## 标准工作流

### 1. VPS 端部署（入口面）

在 VPS 上运行 `vps/t3code-relay-vps.sh`（支持单文件直接运行，默认创建受限隧道用户 `t3tunnel` 并配置 `ClientAliveInterval 15` / `ClientAliveCountMax 3`）：

```bash
# 交互式向导（默认 Caddy 自动 HTTPS，Profile 为 default）
sudo ./vps/t3code-relay-vps.sh setup

# 非交互参数化（示例：指定 Nginx 或自定义 Cloudflare Origin 证书）
sudo ./vps/t3code-relay-vps.sh setup \
  --name default \
  --domain t3.example.com \
  --proxy caddy \
  --remote-port 13773 \
  --non-interactive
```

* 授权 Mac 公钥：`sudo ./vps/t3code-relay-vps.sh add-key --name <profile> --pubkey "<ssh-ed25519 ...>"`
* 查看状态与隧道监听：`sudo ./vps/t3code-relay-vps.sh status [--name <profile>]`
* 卸载指定 Profile：`sudo ./vps/t3code-relay-vps.sh uninstall --name <profile> [--remove-user]`

### 2. Mac 端部署（执行面）

在本地 Mac 上运行 `mac/t3code-relay.sh`（可用 `install-cli` 安装到 `~/.local/bin/t3code-relay`）：

```bash
# 交互式配置（生成专用 ed25519 密钥、辅助推送公钥、预检隧道、写入并启动 launchd）
./mac/t3code-relay.sh setup

# 可选：幂等写入 T3 Code 遥测禁用环境变量到 ~/.zshrc
./mac/t3code-relay.sh telemetry-off
```

* 生命周期管理：`start` / `stop` / `restart` / `status` / `logs [-f]` / `list` / `uninstall [--remove-key]`
* 多台 Mac 共用同一台 VPS：双端均传入 `--name <profile>`（如 `work`）并分配独立的 `--domain` 与 `--remote-port`（如 `13774`）。

### 3. 生成公网配对链接

不要把 `t3 pair` 默认输出的 `http://127.0.0.1:3773` 直接交给手机端，统一使用封装命令自动替换为公网 HTTPS 域名：

```bash
./mac/t3code-relay.sh pair [--name <profile>]
```

### 4. 排障决策树

遇到连不上、断流或 502 时，按以下顺序定位：

1. **先跑一键诊断**：`./mac/t3code-relay.sh doctor [--name <profile>]`，定位是 5 个环节中的哪一环异常。
2. **本地端口冲突或未监听（环节 1）**：运行 `lsof -nP -iTCP:3773 -sTCP:LISTEN` 检查 T3 Code 桌面端或 `t3 serve` 是否监听在配置端口，避免重复启动导致端口顺延。
3. **SSH 隧道反复重连 / `remote port forwarding failed`（环节 3-4）**：查看 `./mac/t3code-relay.sh logs`，确认 VPS 端 `/etc/ssh/sshd_config.d/99-t3code-relay.conf` 已生效（45 秒内清理僵尸连接），并在 VPS 执行 `sudo ./vps/t3code-relay-vps.sh status` 检查 `127.0.0.1:<remote_port>` 是否处于监听状态。
4. **公网返回 502/503（环节 5）**：反代已通，问题在上游隧道未连或本地 T3 Code 未启动。
5. **Agent 长对话频繁断连**：若域名套了 Cloudflare 橙色云朵代理（免费版空闲约 100 秒超时），建议将该子域名切为「仅 DNS（灰云）」直连 VPS Caddy/Nginx。
6. **Mac 合盖断连**：提示用户在系统设置开启插电防休眠，或远程期间配合 `caffeinate -s`。
