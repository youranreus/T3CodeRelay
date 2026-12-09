#!/usr/bin/env bash
# T3CodeRelay - macOS 端一键配置、常驻隧道与诊断工具（独立单文件）
# 兼容 macOS 默认 Bash 3.2+，零外部运行时依赖
#
# 链路：
#   Mac T3 Code (127.0.0.1:<local_port>) <--SSH反向隧道(launchd常驻)--
#   VPS (127.0.0.1:<remote_port>) <--Caddy/Nginx(443)-- 手机/远程客户端

set -euo pipefail

VERSION="1.0.0"

# 可通过环境变量覆盖路径（便于测试与自定义部署）
CONFIG_DIR="${T3RELAY_CONFIG_DIR:-${HOME}/.config/t3code-relay}"
LAUNCH_AGENTS_DIR="${T3RELAY_LAUNCH_AGENTS_DIR:-${HOME}/Library/LaunchAgents}"
SSH_DIR="${T3RELAY_SSH_DIR:-${HOME}/.ssh}"
LOG_DIR="${T3RELAY_LOG_DIR:-/tmp}"
ZSHRC_PATH="${T3RELAY_ZSHRC_PATH:-${HOME}/.zshrc}"
INSTALL_BIN_DIR="${T3RELAY_BIN_DIR:-${HOME}/.local/bin}"
DRY_RUN="${T3RELAY_DRY_RUN:-0}"

# 终端颜色
if [[ -t 1 ]]; then
  C_RESET='\033[0m'
  C_RED='\033[0;31m'
  C_GREEN='\033[0;32m'
  C_YELLOW='\033[0;33m'
  C_BLUE='\033[0;34m'
  C_BOLD='\033[1m'
else
  C_RESET='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_BOLD=''
fi

info()  { printf "${C_BLUE}[INFO]${C_RESET} %s\n" "$*"; }
ok()    { printf "${C_GREEN}[ OK ]${C_RESET} %s\n" "$*"; }
warn()  { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*" >&2; }
err()   { printf "${C_RED}[ERR ]${C_RESET} %s\n" "$*" >&2; }
die()   { err "$*"; exit 1; }

usage() {
  cat <<'EOF'
T3CodeRelay macOS 端管理工具 (v1.0.0)

用法：
  ./t3code-relay.sh <子命令> [选项]

子命令：
  setup          交互式或参数化配置（生成 SSH 密钥、部署公钥、预检隧道、安装 launchd 常驻）
  start          启动 launchd 隧道服务
  stop           停止 launchd 隧道服务
  restart        重启 launchd 隧道服务
  status         查看 Profile 配置、launchd 状态与本地端口状态
  logs           查看隧道运行日志（支持 -f 实时追踪）
  pair           调用 t3 pair 并将配对 URL 自动改写为公网 HTTPS 域名
  doctor         端到端诊断（本地后端 -> SSH 密钥 -> launchd -> 隧道 -> 公网 HTTPS）
  telemetry-off  幂等写入 T3 Code 遥测禁用环境变量到 ~/.zshrc
  install-cli    将本脚本安装到 ~/.local/bin/t3code-relay，方便全局直接调用
  list           列出所有已配置的 Profile
  uninstall      卸载指定 Profile 的 launchd 服务与配置（可选 --remove-key）
  help           显示本帮助信息

常用选项：
  --name <profile>       实例名称（默认：default，多台机器/多域名时使用）
  --vps-host <host>      VPS 公网 IP 或域名
  --vps-port <port>      VPS SSH 端口（默认：22）
  --vps-user <user>      VPS SSH 隧道用户名（默认：t3tunnel）
  --domain <domain>      公网反代域名（如 t3.example.com）
  --local-port <port>    本机 T3 Code 后端端口（默认：3773）
  --remote-port <port>   VPS 回环隧道落点端口（默认：13773）
  --ssh-key <path>       专用 SSH 私钥路径（默认：~/.ssh/id_ed25519_t3code_relay_<name>）
  --admin-ssh <u@host>   可选：用于自动推送公钥的 VPS 管理员 SSH 地址（如 ubuntu@1.2.3.4）
  --skip-preflight       跳过安装前的 SSH 隧道连通性预检
  --no-start             仅写入配置与 plist，暂不启动 launchd
  --non-interactive      非交互模式
  --remove-key           仅用于 uninstall：一并删除该 Profile 专用的 SSH 密钥对
  --dry-run              演练模式（仅生成配置/plist，不执行 launchctl 与远程连接）

示例：
  # 交互式向导（推荐）
  ./t3code-relay.sh setup

  # 一键安装为全局命令
  ./t3code-relay.sh install-cli

  # 生成公网配对链接（自动将 127.0.0.1:3773 替换为 https://<domain>）
  t3code-relay pair

  # 端到端链路自检
  t3code-relay doctor

  # 禁用 T3 Code 遥测环境变量
  t3code-relay telemetry-off
EOF
}

validate_profile_name() {
  local name="$1"
  if [[ ! "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$ ]]; then
    die "无效的 Profile 名称 '$name'（仅允许字母、数字、- 和 _，且需以字母或数字开头，最长 32 位）"
  fi
}

validate_domain() {
  local domain="$1"
  if [[ ! "$domain" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$ ]]; then
    die "无效的域名格式：'$domain'（示例：t3.example.com）"
  fi
}

validate_port() {
  local port="$1"
  local min_port="${2:-1024}"
  if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < min_port || port > 65535 )); then
    die "无效端口号：'$port'（必须在 ${min_port}-65535 之间）"
  fi
}

xml_escape() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  s="${s//\"/&quot;}"
  s="${s//\'/&apos;}"
  printf "%s" "$s"
}

prompt_with_default() {
  local prompt_msg="$1"
  local default_val="$2"
  local answer=""
  if [[ -n "$default_val" ]]; then
    printf "%s [%s]: " "$prompt_msg" "$default_val" >&2
  else
    printf "%s: " "$prompt_msg" >&2
  fi
  IFS= read -r answer || true
  if [[ -z "$answer" ]]; then
    printf "%s" "$default_val"
  else
    printf "%s" "$answer"
  fi
}

profile_env_path() {
  printf "%s/%s.env" "$CONFIG_DIR" "$1"
}

plist_label() {
  printf "local.t3code-relay.%s" "$1"
}

plist_path() {
  printf "%s/%s.plist" "$LAUNCH_AGENTS_DIR" "$(plist_label "$1")"
}

log_stdout_path() {
  printf "%s/t3code-relay-%s.log" "$LOG_DIR" "$1"
}

log_stderr_path() {
  printf "%s/t3code-relay-%s.err" "$LOG_DIR" "$1"
}

default_ssh_key_path() {
  printf "%s/id_ed25519_t3code_relay_%s" "$SSH_DIR" "$1"
}

load_profile() {
  local name="$1"
  local env_file
  env_file="$(profile_env_path "$name")"
  [[ -f "$env_file" ]] || return 1
  PROFILE_NAME=""
  VPS_HOST=""
  VPS_PORT=""
  VPS_USER=""
  DOMAIN=""
  LOCAL_PORT=""
  REMOTE_PORT=""
  SSH_KEY=""
  # shellcheck disable=SC1090
  source "$env_file"
}

save_profile() {
  local name="$1"
  local vps_host="$2"
  local vps_port="$3"
  local vps_user="$4"
  local domain="$5"
  local local_port="$6"
  local remote_port="$7"
  local ssh_key="$8"

  mkdir -p "$CONFIG_DIR"
  chmod 700 "$CONFIG_DIR"
  local env_file
  env_file="$(profile_env_path "$name")"

  cat > "$env_file" <<EOF
# T3CodeRelay macOS Profile: ${name}
PROFILE_NAME="${name}"
VPS_HOST="${vps_host}"
VPS_PORT="${vps_port}"
VPS_USER="${vps_user}"
DOMAIN="${domain}"
LOCAL_PORT="${local_port}"
REMOTE_PORT="${remote_port}"
SSH_KEY="${ssh_key}"
EOF
  chmod 600 "$env_file"
  ok "已保存配置：${env_file}"
}

ensure_ssh_key() {
  local key_path="$1"
  local name="$2"
  mkdir -p "$(dirname "$key_path")"
  chmod 700 "$(dirname "$key_path")" 2>/dev/null || true

  if [[ -f "$key_path" ]]; then
    ok "复用已有 SSH 密钥：${key_path}"
    chmod 600 "$key_path" 2>/dev/null || true
    if [[ ! -f "${key_path}.pub" ]]; then
      ssh-keygen -y -f "$key_path" > "${key_path}.pub"
      chmod 644 "${key_path}.pub"
    fi
  else
    info "正在生成专用 ed25519 SSH 密钥：${key_path}"
    ssh-keygen -t ed25519 -f "$key_path" -N "" -C "t3code-relay-${name}@$(hostname -s 2>/dev/null || echo mac)" >/dev/null
    chmod 600 "$key_path"
    chmod 644 "${key_path}.pub"
    ok "已生成专用 SSH 密钥：${key_path}"
  fi
}

deploy_pubkey_via_admin() {
  local admin_ssh="$1"
  local vps_port="$2"
  local vps_user="$3"
  local pubkey="$4"

  info "正在通过管理员 SSH (${admin_ssh}) 将公钥写入 VPS 用户 '${vps_user}' 的 authorized_keys..."
  # 通过 stdin 传入公钥，避免引号注入风险
  if printf "%s\n" "$pubkey" | ssh -p "$vps_port" "$admin_ssh" \
    "sudo bash -c 'u=\$1; h=\$(eval echo ~\$u); mkdir -p \"\$h/.ssh\"; touch \"\$h/.ssh/authorized_keys\"; k=\$(cat); grep -qxF \"\$k\" \"\$h/.ssh/authorized_keys\" || printf \"%s\n\" \"\$k\" >> \"\$h/.ssh/authorized_keys\"; chown -R \"\$u:\$u\" \"\$h/.ssh\"; chmod 700 \"\$h/.ssh\"; chmod 600 \"\$h/.ssh/authorized_keys\"' _ '${vps_user}'"; then
    ok "公钥已成功推送到 VPS（用户：${vps_user}）"
    return 0
  else
    warn "自动推送公钥失败，请改用下方手动命令在 VPS 上授权"
    return 1
  fi
}

preflight_tunnel() {
  local vps_host="$1"
  local vps_port="$2"
  local vps_user="$3"
  local ssh_key="$4"
  local local_port="$5"
  local remote_port="$6"

  info "正在执行 SSH 反向隧道预检（${vps_user}@${vps_host}:${vps_port} -> 127.0.0.1:${remote_port}）..."
  local err_tmp
  err_tmp="$(mktemp /tmp/t3code-relay-preflight.XXXXXX)"

  /usr/bin/ssh -NT \
    -p "$vps_port" \
    -i "$ssh_key" \
    -o IdentitiesOnly=yes \
    -o BatchMode=yes \
    -o ConnectTimeout=8 \
    -o StrictHostKeyChecking=accept-new \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=10 \
    -o ServerAliveCountMax=2 \
    -R "127.0.0.1:${remote_port}:127.0.0.1:${local_port}" \
    "${vps_user}@${vps_host}" >/dev/null 2>"$err_tmp" &
  local pid=$!

  local i=0
  local alive=1
  while (( i < 3 )); do
    sleep 1
    if ! kill -0 "$pid" 2>/dev/null; then
      alive=0
      break
    fi
    i=$((i + 1))
  done

  if [[ "$alive" == "1" ]]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$err_tmp"
    ok "SSH 反向隧道预检通过！"
    return 0
  else
    wait "$pid" 2>/dev/null || true
    err "SSH 反向隧道预检失败，错误输出："
    sed 's/^/  /' "$err_tmp" >&2
    rm -f "$err_tmp"
    return 1
  fi
}

write_launchd_plist() {
  local name="$1"
  local vps_host="$2"
  local vps_port="$3"
  local vps_user="$4"
  local ssh_key="$5"
  local local_port="$6"
  local remote_port="$7"

  mkdir -p "$LAUNCH_AGENTS_DIR"
  local label pfile out_log err_log
  label="$(plist_label "$name")"
  pfile="$(plist_path "$name")"
  out_log="$(log_stdout_path "$name")"
  err_log="$(log_stderr_path "$name")"

  cat > "$pfile" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$label")</string>

  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/ssh</string>
    <string>-NT</string>
    <string>-p</string>
    <string>$(xml_escape "$vps_port")</string>
    <string>-i</string>
    <string>$(xml_escape "$ssh_key")</string>
    <string>-o</string>
    <string>IdentitiesOnly=yes</string>
    <string>-o</string>
    <string>BatchMode=yes</string>
    <string>-o</string>
    <string>StrictHostKeyChecking=accept-new</string>
    <string>-o</string>
    <string>ExitOnForwardFailure=yes</string>
    <string>-o</string>
    <string>ServerAliveInterval=20</string>
    <string>-o</string>
    <string>ServerAliveCountMax=3</string>
    <string>-R</string>
    <string>127.0.0.1:$(xml_escape "$remote_port"):127.0.0.1:$(xml_escape "$local_port")</string>
    <string>$(xml_escape "${vps_user}@${vps_host}")</string>
  </array>

  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>10</integer>

  <key>StandardOutPath</key>
  <string>$(xml_escape "$out_log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$err_log")</string>
</dict>
</plist>
EOF

  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$pfile" >/dev/null || die "生成的 plist 语法校验失败：${pfile}"
  fi
  ok "已写入 LaunchAgent：${pfile}"
}

launchd_domain() {
  printf "gui/%s" "$(id -u)"
}

launchd_start() {
  local name="$1"
  local pfile label dom
  pfile="$(plist_path "$name")"
  label="$(plist_label "$name")"
  dom="$(launchd_domain)"

  [[ -f "$pfile" ]] || die "未找到 LaunchAgent：${pfile}，请先运行 setup"
  if [[ "$DRY_RUN" == "1" ]]; then
    info "[dry-run] 跳过 launchctl bootstrap ${dom} ${pfile}"
    return 0
  fi

  # 若已加载则先卸载再重新加载，保证配置生效
  launchctl bootout "${dom}/${label}" >/dev/null 2>&1 || true
  launchctl bootstrap "$dom" "$pfile"
  launchctl kickstart -k "${dom}/${label}" >/dev/null 2>&1 || true
  ok "已启动常驻隧道服务：${label}"
}

launchd_stop() {
  local name="$1"
  local label dom
  label="$(plist_label "$name")"
  dom="$(launchd_domain)"

  if [[ "$DRY_RUN" == "1" ]]; then
    info "[dry-run] 跳过 launchctl bootout ${dom}/${label}"
    return 0
  fi

  if launchctl bootout "${dom}/${label}" >/dev/null 2>&1; then
    ok "已停止隧道服务：${label}"
  else
    info "隧道服务 ${label} 当前未运行"
  fi
}

is_local_port_listening() {
  local port="$1"
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1
    return $?
  fi
  return 1
}

cmd_setup() {
  local name="default"
  local vps_host=""
  local vps_port="22"
  local vps_user="t3tunnel"
  local domain=""
  local local_port="3773"
  local remote_port="13773"
  local ssh_key=""
  local admin_ssh=""
  local skip_preflight=0
  local no_start=0
  local non_interactive=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)            name="$2"; shift 2 ;;
      --vps-host)        vps_host="$2"; shift 2 ;;
      --vps-port)        vps_port="$2"; shift 2 ;;
      --vps-user)        vps_user="$2"; shift 2 ;;
      --domain)          domain="$2"; shift 2 ;;
      --local-port)      local_port="$2"; shift 2 ;;
      --remote-port)     remote_port="$2"; shift 2 ;;
      --ssh-key)         ssh_key="$2"; shift 2 ;;
      --admin-ssh)       admin_ssh="$2"; shift 2 ;;
      --skip-preflight)  skip_preflight=1; shift ;;
      --no-start)        no_start=1; shift ;;
      --non-interactive) non_interactive=1; shift ;;
      --dry-run)         DRY_RUN=1; shift ;;
      -h|--help)         usage; exit 0 ;;
      *)                 die "未知参数：$1（运行 '$0 help' 查看用法）" ;;
    esac
  done

  validate_profile_name "$name"

  if load_profile "$name" 2>/dev/null; then
    [[ -z "$vps_host" ]] && vps_host="$VPS_HOST"
    [[ "$vps_port" == "22" && -n "$VPS_PORT" ]] && vps_port="$VPS_PORT"
    [[ "$vps_user" == "t3tunnel" && -n "$VPS_USER" ]] && vps_user="$VPS_USER"
    [[ -z "$domain" ]] && domain="$DOMAIN"
    [[ "$local_port" == "3773" && -n "$LOCAL_PORT" ]] && local_port="$LOCAL_PORT"
    [[ "$remote_port" == "13773" && -n "$REMOTE_PORT" ]] && remote_port="$REMOTE_PORT"
    [[ -z "$ssh_key" ]] && ssh_key="$SSH_KEY"
  fi
  [[ -z "$ssh_key" ]] && ssh_key="$(default_ssh_key_path "$name")"

  if [[ "$non_interactive" == "0" ]]; then
    printf "${C_BOLD}=== T3CodeRelay macOS 端配置向导（Profile: %s）===${C_RESET}\n" "$name"
    vps_host="$(prompt_with_default "VPS 公网 IP 或域名" "$vps_host")"
    vps_port="$(prompt_with_default "VPS SSH 端口" "$vps_port")"
    vps_user="$(prompt_with_default "VPS SSH 隧道用户名" "$vps_user")"
    domain="$(prompt_with_default "公网反代域名（如 t3.example.com）" "$domain")"
    local_port="$(prompt_with_default "本机 T3 Code 后端端口" "$local_port")"
    remote_port="$(prompt_with_default "VPS 回环隧道落点端口" "$remote_port")"
    ssh_key="$(prompt_with_default "专用 SSH 私钥路径" "$ssh_key")"
  fi

  [[ -n "$vps_host" ]] || die "必须指定 --vps-host（VPS 公网 IP 或域名）"
  [[ -n "$domain" ]]   || die "必须指定 --domain（公网反代域名）"
  validate_domain "$domain"
  validate_port "$vps_port" 1
  validate_port "$local_port" 1024
  validate_port "$remote_port" 1024

  # 1. 生成或复用专用 SSH 密钥
  ensure_ssh_key "$ssh_key" "$name"
  local pubkey
  pubkey="$(head -n 1 "${ssh_key}.pub")"

  # 2. 公钥部署辅助
  if [[ -n "$admin_ssh" && "$DRY_RUN" != "1" ]]; then
    deploy_pubkey_via_admin "$admin_ssh" "$vps_port" "$vps_user" "$pubkey" || true
  elif [[ "$non_interactive" == "0" && "$DRY_RUN" != "1" ]]; then
    echo ""
    printf "${C_BOLD}--- 公钥授权 ---${C_RESET}\n"
    echo "本机专用公钥："
    echo "  ${pubkey}"
    echo ""
    echo "若尚未在 VPS 上授权该公钥，请在 VPS 上运行："
    echo "  sudo ./t3code-relay-vps.sh add-key --name ${name} --pubkey \"${pubkey}\""
    echo ""
    local push_admin
    push_admin="$(prompt_with_default "或输入 VPS 管理员 SSH（如 ubuntu@${vps_host}）由本脚本自动推送，直接回车跳过" "")"
    if [[ -n "$push_admin" ]]; then
      deploy_pubkey_via_admin "$push_admin" "$vps_port" "$vps_user" "$pubkey" || true
    fi
  fi

  # 3. 保存配置与生成 LaunchAgent plist
  save_profile "$name" "$vps_host" "$vps_port" "$vps_user" "$domain" "$local_port" "$remote_port" "$ssh_key"
  write_launchd_plist "$name" "$vps_host" "$vps_port" "$vps_user" "$ssh_key" "$local_port" "$remote_port"

  # 4. 隧道连通性预检
  if [[ "$skip_preflight" == "0" && "$DRY_RUN" != "1" ]]; then
    if ! preflight_tunnel "$vps_host" "$vps_port" "$vps_user" "$ssh_key" "$local_port" "$remote_port"; then
      warn "预检未通过，已保存配置与 plist，但暂不启动 launchd。"
      warn "请先确认已在 VPS 授权上方公钥，再运行：$0 start --name ${name}"
      return 1
    fi
  fi

  # 5. 启动 launchd
  if [[ "$no_start" == "0" ]]; then
    launchd_start "$name"
  else
    info "已指定 --no-start，跳过启动。稍后可运行：$0 start --name ${name}"
  fi

  echo ""
  printf "${C_BOLD}=== 配置完成 ===${C_RESET}\n"
  echo "  公网地址 : https://${domain}"
  echo "  下一步   : 运行 '$0 pair --name ${name}' 获取公网配对链接"
  echo "  自检诊断 : 运行 '$0 doctor --name ${name}'"
}

cmd_start() {
  local name="default"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)    name="$2"; shift 2 ;;
      --dry-run) DRY_RUN=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *)         die "未知参数：$1" ;;
    esac
  done
  validate_profile_name "$name"
  load_profile "$name" || die "未找到 Profile '${name}'，请先运行 setup"
  launchd_start "$name"
}

cmd_stop() {
  local name="default"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)    name="$2"; shift 2 ;;
      --dry-run) DRY_RUN=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *)         die "未知参数：$1" ;;
    esac
  done
  validate_profile_name "$name"
  launchd_stop "$name"
}

cmd_restart() {
  local name="default"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)    name="$2"; shift 2 ;;
      --dry-run) DRY_RUN=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *)         die "未知参数：$1" ;;
    esac
  done
  validate_profile_name "$name"
  load_profile "$name" || die "未找到 Profile '${name}'，请先运行 setup"
  launchd_stop "$name"
  launchd_start "$name"
}

cmd_list() {
  if [[ ! -d "$CONFIG_DIR" ]]; then
    info "尚未配置任何 Profile（目录 ${CONFIG_DIR} 不存在）"
    return 0
  fi
  local found=0 f
  printf "%-14s %-26s %-22s %-14s\n" "PROFILE" "DOMAIN" "VPS" "PORT_MAP"
  printf "%-14s %-26s %-22s %-14s\n" "-------" "------" "---" "--------"
  for f in "$CONFIG_DIR"/*.env; do
    [[ -f "$f" ]] || continue
    found=1
    local p_name p_domain p_host p_user p_lport p_rport
    p_name="$(awk -F'"' '/^PROFILE_NAME=/{print $2}' "$f")"
    p_domain="$(awk -F'"' '/^DOMAIN=/{print $2}' "$f")"
    p_host="$(awk -F'"' '/^VPS_HOST=/{print $2}' "$f")"
    p_user="$(awk -F'"' '/^VPS_USER=/{print $2}' "$f")"
    p_lport="$(awk -F'"' '/^LOCAL_PORT=/{print $2}' "$f")"
    p_rport="$(awk -F'"' '/^REMOTE_PORT=/{print $2}' "$f")"
    printf "%-14s %-26s %-22s %-14s\n" "$p_name" "$p_domain" "${p_user}@${p_host}" "${p_lport}->${p_rport}"
  done
  if [[ "$found" == "0" ]]; then
    info "尚未配置任何 Profile"
  fi
}

cmd_status() {
  local name="default"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)    name="$2"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *)         die "未知参数：$1" ;;
    esac
  done

  validate_profile_name "$name"
  load_profile "$name" || die "未找到 Profile '${name}'，请先运行 setup"

  local label dom
  label="$(plist_label "$name")"
  dom="$(launchd_domain)"

  printf "${C_BOLD}=== T3CodeRelay 状态（Profile: %s）===${C_RESET}\n" "$PROFILE_NAME"
  echo "  公网域名    : https://${DOMAIN}"
  echo "  VPS 目标    : ${VPS_USER}@${VPS_HOST}:${VPS_PORT}"
  echo "  端口映射    : Mac 127.0.0.1:${LOCAL_PORT} -> VPS 127.0.0.1:${REMOTE_PORT}"
  echo "  SSH 私钥    : ${SSH_KEY}"
  echo "  日志文件    : $(log_stderr_path "$name")"

  if is_local_port_listening "$LOCAL_PORT"; then
    ok "  本地 T3 后端: 127.0.0.1:${LOCAL_PORT} 正在监听"
  else
    warn "  本地 T3 后端: 127.0.0.1:${LOCAL_PORT} 未监听（请启动 T3 Code 桌面端或运行 t3 serve --host 127.0.0.1 --port ${LOCAL_PORT}）"
  fi

  if command -v launchctl >/dev/null 2>&1; then
    local lout
    if lout="$(launchctl print "${dom}/${label}" 2>/dev/null)"; then
      local state pid
      state="$(printf "%s\n" "$lout" | awk -F'= ' '/state =/{print $2; exit}')"
      pid="$(printf "%s\n" "$lout" | awk -F'= ' '/pid =/{print $2; exit}')"
      ok "  launchd 状态: 已加载（state=${state:-unknown}${pid:+, pid=${pid}}）"
    else
      warn "  launchd 状态: 未加载（运行 '$0 start --name ${name}' 启动）"
    fi
  fi
}

cmd_logs() {
  local name="default"
  local follow=0
  local lines=50

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)    name="$2"; shift 2 ;;
      -f|--follow) follow=1; shift ;;
      -n|--lines)  lines="$2"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *)         die "未知参数：$1" ;;
    esac
  done

  validate_profile_name "$name"
  local out_log err_log
  out_log="$(log_stdout_path "$name")"
  err_log="$(log_stderr_path "$name")"

  touch "$out_log" "$err_log" 2>/dev/null || true

  if [[ "$follow" == "1" ]]; then
    info "实时追踪日志（Ctrl+C 退出）：${err_log} / ${out_log}"
    tail -n "$lines" -f "$err_log" "$out_log"
  else
    printf "${C_BOLD}--- stderr (%s) ---${C_RESET}\n" "$err_log"
    tail -n "$lines" "$err_log" || true
    printf "${C_BOLD}--- stdout (%s) ---${C_RESET}\n" "$out_log"
    tail -n "$lines" "$out_log" || true
  fi
}

rewrite_pair_output() {
  local raw="$1"
  local domain="$2"
  local local_port="$3"
  printf "%s\n" "$raw" | sed -E \
    -e "s#https?://(127\.0\.0\.1|localhost|\[::1\]):${local_port}#https://${domain}#g" \
    -e "s#https?://[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:${local_port}#https://${domain}#g"
}

cmd_pair() {
  local name="default"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)    name="$2"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *)         die "未知参数：$1" ;;
    esac
  done

  validate_profile_name "$name"
  load_profile "$name" || die "未找到 Profile '${name}'，请先运行 setup"

  if [[ "$DRY_RUN" != "1" ]] && ! is_local_port_listening "$LOCAL_PORT"; then
    warn "未检测到本机 127.0.0.1:${LOCAL_PORT} 正在监听！"
    warn "请先打开 T3 Code 桌面端，或运行：t3 serve --host 127.0.0.1 --port ${LOCAL_PORT}"
  fi

  local pair_cmd=()
  if [[ -n "${T3RELAY_T3_BIN:-}" ]]; then
    pair_cmd=("${T3RELAY_T3_BIN}" "pair")
  elif command -v t3 >/dev/null 2>&1; then
    pair_cmd=("t3" "pair")
  elif command -v npx >/dev/null 2>&1; then
    pair_cmd=("npx" "--yes" "t3" "pair")
  else
    die "未找到 't3' 或 'npx' 命令，请先安装 T3 Code CLI"
  fi

  info "正在调用 ${pair_cmd[*]} 生成一次性配对码..."
  local raw_out
  if ! raw_out="$("${pair_cmd[@]}" 2>&1)"; then
    err "执行 ${pair_cmd[*]} 失败："
    printf "%s\n" "$raw_out" >&2
    exit 1
  fi

  local rewritten
  rewritten="$(rewrite_pair_output "$raw_out" "$DOMAIN" "$LOCAL_PORT")"

  echo ""
  printf "${C_BOLD}=== 公网配对信息（已自动替换为 https://%s）===${C_RESET}\n" "$DOMAIN"
  printf "%s\n" "$rewritten"
  echo ""
  info "使用方式：在手机/远程客户端的「添加环境 -> 远程连接」中，主机填 https://${DOMAIN}，或直接粘贴上方替换后的完整配对 URL（通常 5 分钟内有效）。"
}

cmd_doctor() {
  local name="default"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)    name="$2"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *)         die "未知参数：$1" ;;
    esac
  done

  validate_profile_name "$name"
  load_profile "$name" || die "未找到 Profile '${name}'，请先运行 setup"

  local failures=0
  printf "${C_BOLD}=== T3CodeRelay 端到端诊断（Profile: %s）===${C_RESET}\n" "$PROFILE_NAME"

  # 1. 本地 T3 Code 端口
  if is_local_port_listening "$LOCAL_PORT"; then
    ok "[1/5] 本地 T3 Code 后端：127.0.0.1:${LOCAL_PORT} 正在监听"
  else
    err "[1/5] 本地 T3 Code 后端：127.0.0.1:${LOCAL_PORT} 未监听"
    echo "      建议：打开 T3 Code 桌面端，或运行 't3 serve --host 127.0.0.1 --port ${LOCAL_PORT}'"
    failures=$((failures + 1))
  fi

  # 2. SSH 私钥存在与权限
  if [[ -f "$SSH_KEY" ]]; then
    local perm
    perm="$(stat -f '%OLp' "$SSH_KEY" 2>/dev/null || stat -c '%a' "$SSH_KEY" 2>/dev/null || echo unknown)"
    if [[ "$perm" == "600" || "$perm" == "400" ]]; then
      ok "[2/5] SSH 专用私钥：${SSH_KEY}（权限 ${perm}）"
    else
      warn "[2/5] SSH 专用私钥权限偏宽（${perm}），建议执行：chmod 600 ${SSH_KEY}"
    fi
  else
    err "[2/5] SSH 专用私钥不存在：${SSH_KEY}"
    failures=$((failures + 1))
  fi

  # 3. launchd 服务状态
  local label dom lout pid=""
  label="$(plist_label "$name")"
  dom="$(launchd_domain)"
  if command -v launchctl >/dev/null 2>&1 && lout="$(launchctl print "${dom}/${label}" 2>/dev/null)"; then
    pid="$(printf "%s\n" "$lout" | awk -F'= ' '/pid =/{print $2; exit}')"
    if [[ -n "$pid" ]]; then
      ok "[3/5] launchd 常驻服务：${label} 运行中（PID ${pid}）"
    else
      err "[3/5] launchd 常驻服务：${label} 已加载但进程未存活"
      echo "      建议：运行 '$0 logs --name ${name}' 查看报错"
      failures=$((failures + 1))
    fi
  else
    err "[3/5] launchd 常驻服务：${label} 未加载"
    echo "      建议：运行 '$0 start --name ${name}'"
    failures=$((failures + 1))
  fi

  # 4. SSH 隧道进程 / 近期错误日志
  local err_log
  err_log="$(log_stderr_path "$name")"
  if [[ -n "$pid" ]] && ps -p "$pid" -o args= 2>/dev/null | grep -Fq "127.0.0.1:${REMOTE_PORT}:127.0.0.1:${LOCAL_PORT}"; then
    ok "[4/5] SSH 反向隧道进程正常（映射 127.0.0.1:${REMOTE_PORT} -> 127.0.0.1:${LOCAL_PORT}）"
  else
    err "[4/5] 未检测到活跃的 SSH 反向隧道进程"
    if [[ -s "$err_log" ]]; then
      echo "      最近错误日志（${err_log}）："
      tail -n 5 "$err_log" | sed 's/^/        /'
    fi
    failures=$((failures + 1))
  fi

  # 5. 公网 HTTPS 连通性
  if command -v curl >/dev/null 2>&1; then
    local http_code
    http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "https://${DOMAIN}/" 2>/dev/null || echo "000")"
    case "$http_code" in
      200|204|301|302|307|308|401|403|404)
        ok "[5/5] 公网 HTTPS 入口可达：https://${DOMAIN}/（HTTP ${http_code}）"
        ;;
      502|503|504)
        err "[5/5] 公网 HTTPS 返回 HTTP ${http_code}（反代已连通，但上游隧道或本地 T3 Code 未响应）"
        echo "      建议：检查第 [1/5] 与 [4/5] 项，或在 VPS 运行 'sudo ./t3code-relay-vps.sh status --name ${name}'"
        failures=$((failures + 1))
        ;;
      000)
        err "[5/5] 无法连接 https://${DOMAIN}/（DNS 解析、443 防火墙或 TLS 证书异常）"
        echo "      建议：检查域名 A 记录、VPS 443 端口及 Caddy/Nginx 状态"
        failures=$((failures + 1))
        ;;
      *)
        warn "[5/5] 公网 HTTPS 返回异常状态码：HTTP ${http_code}"
        ;;
    esac
  else
    warn "[5/5] 未找到 curl，跳过公网 HTTPS 连通性检测"
  fi

  echo ""
  if [[ "$failures" -eq 0 ]]; then
    ok "全部诊断通过！现在可以直接使用 https://${DOMAIN} 进行远程连接。"
    return 0
  else
    err "诊断发现 ${failures} 项异常，请按上方提示排查。"
    return 1
  fi
}

cmd_telemetry_off() {
  local start_marker="# >>> t3code-relay telemetry-off >>>"
  local end_marker="# <<< t3code-relay telemetry-off <<<"

  mkdir -p "$(dirname "$ZSHRC_PATH")"
  touch "$ZSHRC_PATH"

  if grep -Fq "$start_marker" "$ZSHRC_PATH"; then
    ok "已在 ${ZSHRC_PATH} 中检测到 T3 Code 遥测禁用配置，无需重复写入"
  else
    cat >> "$ZSHRC_PATH" <<EOF

${start_marker}
# Disable T3 Code telemetry & OpenTelemetry diagnostics
export DO_NOT_TRACK=1
export T3CODE_TELEMETRY_ENABLED=false
export T3CODE_OTEL_SDK_DISABLED=true
${end_marker}
EOF
    ok "已写入 T3 Code 遥测禁用环境变量到：${ZSHRC_PATH}"
  fi

  info "生效方式："
  echo "  1. 当前终端执行：source ${ZSHRC_PATH}"
  echo "  2. 若正在运行 T3 Code 桌面端，请按 Cmd+Q 彻底退出后重新打开"
}

cmd_install_cli() {
  local self_path target_path
  self_path="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  target_path="${INSTALL_BIN_DIR}/t3code-relay"

  mkdir -p "$INSTALL_BIN_DIR"
  chmod +x "$self_path"
  ln -sf "$self_path" "$target_path"
  ok "已安装全局命令：${target_path} -> ${self_path}"

  case ":${PATH}:" in
    *":${INSTALL_BIN_DIR}:"*)
      ok "${INSTALL_BIN_DIR} 已在 PATH 中，现在可以直接运行 't3code-relay help'"
      ;;
    *)
      warn "${INSTALL_BIN_DIR} 尚未加入 PATH，建议添加到 ~/.zshrc："
      echo "  export PATH=\"${INSTALL_BIN_DIR}:\$PATH\""
      ;;
  esac
}

cmd_uninstall() {
  local name="default"
  local remove_key=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)       name="$2"; shift 2 ;;
      --remove-key) remove_key=1; shift ;;
      --dry-run)    DRY_RUN=1; shift ;;
      -h|--help)    usage; exit 0 ;;
      *)            die "未知参数：$1" ;;
    esac
  done

  validate_profile_name "$name"
  local saved_key=""
  if load_profile "$name" 2>/dev/null; then
    saved_key="$SSH_KEY"
  fi

  launchd_stop "$name"

  local pfile env_file
  pfile="$(plist_path "$name")"
  env_file="$(profile_env_path "$name")"

  if [[ -f "$pfile" ]]; then
    rm -f "$pfile"
    ok "已删除 LaunchAgent：${pfile}"
  fi
  if [[ -f "$env_file" ]]; then
    rm -f "$env_file"
    ok "已删除配置文件：${env_file}"
  fi

  if [[ "$remove_key" == "1" && -n "$saved_key" ]]; then
    rm -f "$saved_key" "${saved_key}.pub"
    ok "已删除专用 SSH 密钥对：${saved_key}"
  fi

  ok "Profile '${name}' 卸载完成"
}

main() {
  local cmd="${1:-help}"
  shift || true
  case "$cmd" in
    setup)         cmd_setup "$@" ;;
    start)         cmd_start "$@" ;;
    stop)          cmd_stop "$@" ;;
    restart)       cmd_restart "$@" ;;
    status)        cmd_status "$@" ;;
    logs)          cmd_logs "$@" ;;
    pair)          cmd_pair "$@" ;;
    doctor)        cmd_doctor "$@" ;;
    telemetry-off) cmd_telemetry_off "$@" ;;
    install-cli)   cmd_install_cli "$@" ;;
    list)          cmd_list "$@" ;;
    uninstall)     cmd_uninstall "$@" ;;
    -h|--help|help) usage ;;
    -v|--version)   echo "t3code-relay v${VERSION}" ;;
    *)             die "未知子命令：'$cmd'（运行 '$0 help' 查看用法）" ;;
  esac
}

main "$@"
