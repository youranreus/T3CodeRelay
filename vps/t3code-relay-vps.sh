#!/usr/bin/env bash
# T3CodeRelay - VPS 端一键配置与管理工具（独立单文件）
# 兼容 Bash 3.2+，适用于 Ubuntu / Debian 及主流 Linux VPS
#
# 链路：
#   手机/远程客户端 --HTTPS:443--> VPS Caddy/Nginx --> 127.0.0.1:<remote_port>
#   <--SSH反向隧道-- Mac 127.0.0.1:<local_port> (T3 Code)

set -euo pipefail

VERSION="1.0.0"

# 可通过环境变量覆盖路径（便于测试与自定义部署）
ETC_DIR="${T3RELAY_ETC_DIR:-/etc/t3code-relay}"
CADDY_DIR="${T3RELAY_CADDY_DIR:-/etc/caddy}"
NGINX_DIR="${T3RELAY_NGINX_DIR:-/etc/nginx}"
SSHD_CONFIG="${T3RELAY_SSHD_CONFIG:-/etc/ssh/sshd_config}"
SSHD_DROPIN="${T3RELAY_SSHD_DROPIN:-/etc/ssh/sshd_config.d/99-t3code-relay.conf}"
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
T3CodeRelay VPS 端配置工具 (v1.0.0)

用法：
  sudo ./t3code-relay-vps.sh <子命令> [选项]

子命令：
  setup       交互式或参数化配置 VPS（受限 SSH 用户 + sshd 保活 + Caddy/Nginx 反代）
  add-key     为指定 Profile 的 SSH 隧道用户授权 Mac 公钥
  status      查看指定 Profile（或全部）的配置、服务状态与隧道监听情况
  list        列出所有已配置的 Profile
  uninstall   卸载指定 Profile（清理反代站点、配置与 sshd 规则）
  help        显示本帮助信息

常用选项：
  --name <profile>        实例名称（默认：default，多台 Mac 共用一台 VPS 时使用）
  --domain <domain>       公网访问域名（如 t3.example.com）
  --proxy <caddy|nginx>   反向代理类型（默认：caddy）
  --remote-port <port>    VPS 回环隧道落点端口（默认：13773，范围 1024-65535）
  --ssh-user <user>       SSH 隧道用户名（默认：t3tunnel）
  --create-user <yes|no>  是否作为专用受限隧道用户创建并加固（默认：yes）
  --tls-cert <path>       自定义 TLS 证书路径（可选，如 Cloudflare Origin 证书）
  --tls-key <path>        自定义 TLS 私钥路径（可选，需与 --tls-cert 成对使用）
  --pubkey <string>       直接传入 SSH 公钥内容（setup / add-key 均支持）
  --pubkey-file <path>    从文件读取 SSH 公钥（setup / add-key 均支持）
  --skip-install          跳过自动安装 Caddy / Nginx
  --non-interactive       非交互模式（缺失必填参数时直接报错退出）
  --remove-user           仅用于 uninstall：当无其他 Profile 复用该受限用户时一并删除
  --dry-run               仅演练并输出将执行的配置，不修改系统服务

示例：
  # 交互式向导（推荐）
  sudo ./t3code-relay-vps.sh setup

  # 非交互一键配置 Caddy + 自动 HTTPS
  sudo ./t3code-relay-vps.sh setup \
    --domain t3.example.com \
    --proxy caddy \
    --remote-port 13773 \
    --non-interactive

  # 添加第二台 Mac（多 Profile）
  sudo ./t3code-relay-vps.sh setup \
    --name work \
    --domain t3-work.example.com \
    --remote-port 13774

  # 授权 Mac 公钥
  sudo ./t3code-relay-vps.sh add-key --name default --pubkey "ssh-ed25519 AAAA..."

  # 查看状态
  sudo ./t3code-relay-vps.sh status
EOF
}

require_root() {
  if [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi
  if [[ "$(id -u)" -ne 0 ]]; then
    die "请使用 root 权限运行（例如：sudo $0 $*）"
  fi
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
  if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1024 || port > 65535 )); then
    die "无效端口号：'$port'（必须在 1024-65535 之间）"
  fi
}

validate_proxy() {
  local proxy="$1"
  if [[ "$proxy" != "caddy" && "$proxy" != "nginx" ]]; then
    die "不支持的反向代理类型：'$proxy'（仅支持 caddy 或 nginx）"
  fi
}

validate_ssh_user() {
  local user="$1"
  if [[ ! "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    die "无效的 Linux 用户名：'$user'"
  fi
}

validate_pubkey() {
  local key="$1"
  if [[ ! "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+ ]]; then
    die "SSH 公钥格式校验失败，请确认传入的是完整的一行 .pub 公钥（如 ssh-ed25519 AAAA...）"
  fi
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
  local name="$1"
  printf "%s/%s.env" "$ETC_DIR" "$name"
}

load_profile() {
  local name="$1"
  local env_file
  env_file="$(profile_env_path "$name")"
  [[ -f "$env_file" ]] || return 1
  PROFILE_NAME=""
  DOMAIN=""
  PROXY_TYPE=""
  REMOTE_PORT=""
  SSH_USER=""
  RESTRICTED_USER=""
  TLS_CERT=""
  TLS_KEY=""
  # shellcheck disable=SC1090
  source "$env_file"
}

save_profile() {
  local name="$1"
  local domain="$2"
  local proxy="$3"
  local remote_port="$4"
  local ssh_user="$5"
  local restricted_user="$6"
  local tls_cert="$7"
  local tls_key="$8"

  mkdir -p "$ETC_DIR"
  chmod 750 "$ETC_DIR"
  local env_file
  env_file="$(profile_env_path "$name")"

  cat > "$env_file" <<EOF
# T3CodeRelay VPS Profile: ${name}
PROFILE_NAME="${name}"
DOMAIN="${domain}"
PROXY_TYPE="${proxy}"
REMOTE_PORT="${remote_port}"
SSH_USER="${ssh_user}"
RESTRICTED_USER="${restricted_user}"
TLS_CERT="${tls_cert}"
TLS_KEY="${tls_key}"
EOF
  chmod 640 "$env_file"
  ok "已保存 Profile 配置：${env_file}"
}

check_port_conflict() {
  local current_name="$1"
  local target_port="$2"
  local target_domain="$3"
  local f
  [[ -d "$ETC_DIR" ]] || return 0
  for f in "$ETC_DIR"/*.env; do
    [[ -f "$f" ]] || continue
    local p_name p_port p_domain
    p_name="$(awk -F'"' '/^PROFILE_NAME=/{print $2}' "$f")"
    p_port="$(awk -F'"' '/^REMOTE_PORT=/{print $2}' "$f")"
    p_domain="$(awk -F'"' '/^DOMAIN=/{print $2}' "$f")"
    if [[ "$p_name" != "$current_name" ]]; then
      if [[ "$p_port" == "$target_port" ]]; then
        die "端口冲突：远端端口 ${target_port} 已被 Profile '${p_name}' 使用，请通过 --remote-port 指定其他端口（如 $((target_port + 1))）"
      fi
      if [[ "$p_domain" == "$target_domain" ]]; then
        die "域名冲突：域名 ${target_domain} 已被 Profile '${p_name}' 使用"
      fi
    fi
  done
}

detect_distro() {
  if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    printf "%s" "${ID:-unknown}"
  else
    printf "unknown"
  fi
}

ensure_tunnel_user() {
  local ssh_user="$1"
  local restricted="$2"

  if [[ "$DRY_RUN" == "1" ]]; then
    info "[dry-run] 跳过创建系统用户 ${ssh_user}（restricted=${restricted}）"
    return 0
  fi

  if [[ "$restricted" == "yes" ]]; then
    if id "$ssh_user" >/dev/null 2>&1; then
      info "专用隧道用户 '${ssh_user}' 已存在，继续复用"
    else
      local nologin_bin="/usr/sbin/nologin"
      [[ -x "$nologin_bin" ]] || nologin_bin="/sbin/nologin"
      [[ -x "$nologin_bin" ]] || nologin_bin="/bin/false"
      info "创建受限隧道用户 '${ssh_user}'（禁止交互式 Shell：${nologin_bin}）..."
      useradd --create-home --shell "$nologin_bin" --comment "T3CodeRelay SSH Tunnel User" "$ssh_user"
      # 锁定密码，仅允许公钥登录
      passwd -l "$ssh_user" >/dev/null 2>&1 || true
      ok "已创建专用受限用户 '${ssh_user}'"
    fi
  else
    if ! id "$ssh_user" >/dev/null 2>&1; then
      die "指定的已有用户 '${ssh_user}' 不存在，请检查 --ssh-user 或改用 --create-user yes"
    fi
    info "复用已有 SSH 用户 '${ssh_user}'"
  fi

  # 初始化 .ssh 目录权限
  local user_home
  user_home="$(eval echo "~${ssh_user}")"
  mkdir -p "${user_home}/.ssh"
  touch "${user_home}/.ssh/authorized_keys"
  chown -R "${ssh_user}:${ssh_user}" "${user_home}/.ssh"
  chmod 700 "${user_home}/.ssh"
  chmod 600 "${user_home}/.ssh/authorized_keys"
}

authorize_pubkey_for_user() {
  local ssh_user="$1"
  local pubkey="$2"
  validate_pubkey "$pubkey"

  if [[ "$DRY_RUN" == "1" ]]; then
    info "[dry-run] 将把公钥写入 ${ssh_user} 的 authorized_keys"
    return 0
  fi

  local user_home auth_file
  user_home="$(eval echo "~${ssh_user}")"
  auth_file="${user_home}/.ssh/authorized_keys"
  mkdir -p "${user_home}/.ssh"
  touch "$auth_file"

  if grep -qxF "$pubkey" "$auth_file"; then
    info "该公钥已存在于 ${auth_file} 中，无需重复添加"
  else
    printf "%s\n" "$pubkey" >> "$auth_file"
    ok "已将公钥写入 ${auth_file}"
  fi

  chown -R "${ssh_user}:${ssh_user}" "${user_home}/.ssh"
  chmod 700 "${user_home}/.ssh"
  chmod 600 "$auth_file"
}

rebuild_sshd_dropin() {
  local include_permit_listen="${1:-1}"
  local dropin_dir
  dropin_dir="$(dirname "$SSHD_DROPIN")"
  mkdir -p "$dropin_dir"

  # 收集所有现存 Profile
  local env_files=()
  local f
  if [[ -d "$ETC_DIR" ]]; then
    for f in "$ETC_DIR"/*.env; do
      [[ -f "$f" ]] && env_files+=("$f")
    done
  fi

  if [[ "${#env_files[@]}" -eq 0 ]]; then
    if [[ -f "$SSHD_DROPIN" ]]; then
      rm -f "$SSHD_DROPIN"
      ok "已移除无用 sshd 配置：${SSHD_DROPIN}"
    fi
    return 0
  fi

  # 备份旧配置用于回滚
  local backup_file=""
  if [[ -f "$SSHD_DROPIN" ]]; then
    backup_file="${SSHD_DROPIN}.bak.$$"
    cp "$SSHD_DROPIN" "$backup_file"
  fi

  # 收集受限用户列表（去重，兼容 Bash 3.2）
  local restricted_users=""
  for f in "${env_files[@]}"; do
    local r_flag u_name
    r_flag="$(awk -F'"' '/^RESTRICTED_USER=/{print $2}' "$f")"
    u_name="$(awk -F'"' '/^SSH_USER=/{print $2}' "$f")"
    if [[ "$r_flag" == "yes" && -n "$u_name" ]]; then
      case " ${restricted_users} " in
        *" ${u_name} "*) ;;
        *) restricted_users="${restricted_users} ${u_name}" ;;
      esac
    fi
  done

  {
    printf "# Managed by T3CodeRelay (do not edit manually)\n"
    printf "# 快速清理断网后的僵尸 SSH 隧道连接，避免远端回环端口残留占用\n"
    printf "ClientAliveInterval 15\n"
    printf "ClientAliveCountMax 3\n"

    local u
    for u in $restricted_users; do
      local ports=""
      for f in "${env_files[@]}"; do
        local f_user f_port f_restricted
        f_user="$(awk -F'"' '/^SSH_USER=/{print $2}' "$f")"
        f_port="$(awk -F'"' '/^REMOTE_PORT=/{print $2}' "$f")"
        f_restricted="$(awk -F'"' '/^RESTRICTED_USER=/{print $2}' "$f")"
        if [[ "$f_restricted" == "yes" && "$f_user" == "$u" && -n "$f_port" ]]; then
          ports="${ports} 127.0.0.1:${f_port}"
        fi
      done
      ports="${ports# }"
      printf "\nMatch User %s\n" "$u"
      printf "    AllowTcpForwarding remote\n"
      printf "    GatewayPorts no\n"
      printf "    X11Forwarding no\n"
      printf "    PermitTTY no\n"
      printf "    AllowAgentForwarding no\n"
      printf "    PermitOpen none\n"
      if [[ "$include_permit_listen" == "1" && -n "$ports" ]]; then
        printf "    PermitListen %s\n" "$ports"
      fi
    done
  } > "$SSHD_DROPIN"
  chmod 644 "$SSHD_DROPIN"

  # 检查主 sshd_config 是否包含 Include sshd_config.d/*.conf
  if [[ -f "$SSHD_CONFIG" ]] && ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG"; then
    warn "${SSHD_CONFIG} 中未检测到 'Include /etc/ssh/sshd_config.d/*.conf'，请确认当前 OpenSSH 版本支持 Include 指令并手动检查"
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    ok "[dry-run] 已生成 sshd 配置：${SSHD_DROPIN}"
    [[ -n "$backup_file" ]] && rm -f "$backup_file"
    return 0
  fi

  if command -v sshd >/dev/null 2>&1; then
    if ! sshd -t 2>/dev/null; then
      if [[ "$include_permit_listen" == "1" ]]; then
        warn "sshd -t 校验未通过（可能是旧版 OpenSSH 不支持 PermitListen），正在降级重试..."
        [[ -n "$backup_file" ]] && rm -f "$backup_file"
        rebuild_sshd_dropin 0
        return $?
      fi
      err "sshd -t 校验失败，正在自动回滚 ${SSHD_DROPIN} 以保护现有 SSH 连接！"
      if [[ -n "$backup_file" ]]; then
        mv "$backup_file" "$SSHD_DROPIN"
      else
        rm -f "$SSHD_DROPIN"
      fi
      die "sshd 配置校验失败，已回滚。请手动运行 'sshd -t' 排查原因。"
    fi
    [[ -n "$backup_file" ]] && rm -f "$backup_file"
    ok "sshd -t 校验通过：${SSHD_DROPIN}"
    reload_sshd
  else
    [[ -n "$backup_file" ]] && rm -f "$backup_file"
    warn "未找到 sshd 命令，跳过校验与重载"
  fi
}

reload_sshd() {
  if [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet sshd 2>/dev/null; then
      systemctl reload sshd && ok "已重载 sshd 服务" && return 0
    elif systemctl is-active --quiet ssh 2>/dev/null; then
      systemctl reload ssh && ok "已重载 ssh 服务" && return 0
    fi
  fi
  if command -v service >/dev/null 2>&1; then
    service ssh reload >/dev/null 2>&1 || service sshd reload >/dev/null 2>&1 || true
    ok "已尝试重载 SSH 服务"
  fi
}

install_caddy_if_needed() {
  local skip_install="$1"
  if command -v caddy >/dev/null 2>&1; then
    ok "已检测到 Caddy：$(caddy version 2>/dev/null | head -n 1)"
    return 0
  fi
  if [[ "$skip_install" == "1" || "$DRY_RUN" == "1" ]]; then
    warn "未检测到 Caddy（已跳过自动安装），请自行安装 Caddy 后重载配置"
    return 0
  fi

  local distro
  distro="$(detect_distro)"
  if [[ "$distro" == "ubuntu" || "$distro" == "debian" ]]; then
    info "检测到 ${distro}，正在通过官方源安装 Caddy..."
    apt-get update -qq
    apt-get install -y -qq debian-keyring debian-archive-keyring apt-transport-https curl gnupg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg --yes
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' -o /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -qq
    apt-get install -y -qq caddy
    systemctl enable --now caddy >/dev/null 2>&1 || true
    ok "Caddy 安装完成"
  else
    die "当前系统（${distro}）不支持自动安装 Caddy，请参考 https://caddyserver.com/docs/install 手动安装后重新运行（或追加 --skip-install）"
  fi
}

install_nginx_if_needed() {
  local skip_install="$1"
  if command -v nginx >/dev/null 2>&1; then
    ok "已检测到 Nginx：$(nginx -v 2>&1)"
    return 0
  fi
  if [[ "$skip_install" == "1" || "$DRY_RUN" == "1" ]]; then
    warn "未检测到 Nginx（已跳过自动安装），请自行安装 Nginx 后重载配置"
    return 0
  fi

  local distro
  distro="$(detect_distro)"
  if [[ "$distro" == "ubuntu" || "$distro" == "debian" ]]; then
    info "检测到 ${distro}，正在安装 Nginx..."
    apt-get update -qq
    apt-get install -y -qq nginx
    systemctl enable --now nginx >/dev/null 2>&1 || true
    ok "Nginx 安装完成"
  else
    die "当前系统（${distro}）不支持自动安装 Nginx，请手动安装后重新运行（或追加 --skip-install）"
  fi
}

write_caddy_site() {
  local name="$1"
  local domain="$2"
  local remote_port="$3"
  local tls_cert="$4"
  local tls_key="$5"

  local conf_dir="${CADDY_DIR}/conf.d"
  local main_caddyfile="${CADDY_DIR}/Caddyfile"
  local site_file="${conf_dir}/t3code-relay-${name}.caddy"

  mkdir -p "$conf_dir"

  # 确保主 Caddyfile 引入 conf.d/*.caddy
  if [[ ! -f "$main_caddyfile" ]]; then
    printf "# Managed by T3CodeRelay\nimport %s/*.caddy\n" "$conf_dir" > "$main_caddyfile"
  elif ! grep -Fq "import ${conf_dir}/*.caddy" "$main_caddyfile"; then
    printf "\n# Added by T3CodeRelay\nimport %s/*.caddy\n" "$conf_dir" >> "$main_caddyfile"
  fi

  {
    printf "# T3CodeRelay Profile: %s\n" "$name"
    printf "%s {\n" "$domain"
    if [[ -n "$tls_cert" && -n "$tls_key" ]]; then
      printf "    tls %s %s\n" "$tls_cert" "$tls_key"
    fi
    cat <<EOF
    encode zstd gzip

    header {
        X-Content-Type-Options "nosniff"
        X-Frame-Options "DENY"
        Referrer-Policy "no-referrer"
        -Server
    }

    reverse_proxy 127.0.0.1:${remote_port} {
        flush_interval -1
        stream_close_delay 5m
        header_up Host {host}
        header_up X-Real-IP {remote_host}
        header_up X-Forwarded-For {remote_host}
        header_up X-Forwarded-Proto {scheme}
    }
}
EOF
  } > "$site_file"

  ok "已写入 Caddy 站点配置：${site_file}"

  if [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi

  if command -v caddy >/dev/null 2>&1; then
    caddy validate --config "$main_caddyfile" --adapter caddyfile >/dev/null 2>&1 || \
      warn "caddy validate 返回非零状态，请手动运行 'caddy validate --config ${main_caddyfile}' 检查"
    if command -v systemctl >/dev/null 2>&1; then
      systemctl enable caddy >/dev/null 2>&1 || true
      systemctl reload caddy 2>/dev/null || systemctl restart caddy
      ok "已重载 Caddy 服务"
    fi
  fi
}

write_nginx_site() {
  local name="$1"
  local domain="$2"
  local remote_port="$3"
  local tls_cert="$4"
  local tls_key="$5"

  local cert_path="${tls_cert:-/etc/letsencrypt/live/${domain}/fullchain.pem}"
  local key_path="${tls_key:-/etc/letsencrypt/live/${domain}/privkey.pem}"

  local site_file enabled_link=""
  if [[ -d "${NGINX_DIR}/sites-available" && -d "${NGINX_DIR}/sites-enabled" ]]; then
    site_file="${NGINX_DIR}/sites-available/t3code-relay-${name}.conf"
    enabled_link="${NGINX_DIR}/sites-enabled/t3code-relay-${name}.conf"
  else
    mkdir -p "${NGINX_DIR}/conf.d"
    site_file="${NGINX_DIR}/conf.d/t3code-relay-${name}.conf"
  fi

  cat > "$site_file" <<EOF
# T3CodeRelay Profile: ${name}
server {
    listen 80;
    listen [::]:80;
    server_name ${domain};
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name ${domain};

    ssl_certificate     ${cert_path};
    ssl_certificate_key ${key_path};
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "DENY" always;
    add_header Referrer-Policy "no-referrer" always;

    location / {
        proxy_pass http://127.0.0.1:${remote_port};
        proxy_http_version 1.1;

        # WebSocket 长连接支持
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";

        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        proxy_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
EOF

  if [[ -n "$enabled_link" ]]; then
    ln -sf "$site_file" "$enabled_link"
  fi

  ok "已写入 Nginx 站点配置：${site_file}"

  if [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi

  if [[ ! -f "$cert_path" || ! -f "$key_path" ]]; then
    warn "未检测到 TLS 证书文件："
    warn "  cert: ${cert_path}"
    warn "  key : ${key_path}"
    warn "请先通过 certbot 申请证书（例如：sudo certbot certonly --nginx -d ${domain}）或使用 --tls-cert/--tls-key 指定已有证书，再执行 sudo nginx -t && sudo systemctl reload nginx"
    return 0
  fi

  if command -v nginx >/dev/null 2>&1; then
    nginx -t || die "nginx -t 校验失败，请检查 ${site_file}"
    if command -v systemctl >/dev/null 2>&1; then
      systemctl reload nginx 2>/dev/null || systemctl restart nginx
      ok "已重载 Nginx 服务"
    fi
  fi
}

remove_proxy_site() {
  local name="$1"
  local proxy="$2"
  local removed=0

  local caddy_file="${CADDY_DIR}/conf.d/t3code-relay-${name}.caddy"
  if [[ -f "$caddy_file" ]]; then
    rm -f "$caddy_file"
    ok "已删除 Caddy 站点：${caddy_file}"
    removed=1
    if [[ "$DRY_RUN" != "1" ]] && command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet caddy 2>/dev/null; then
      systemctl reload caddy 2>/dev/null || true
    fi
  fi

  local nginx_avail="${NGINX_DIR}/sites-available/t3code-relay-${name}.conf"
  local nginx_enabled="${NGINX_DIR}/sites-enabled/t3code-relay-${name}.conf"
  local nginx_confd="${NGINX_DIR}/conf.d/t3code-relay-${name}.conf"
  if [[ -L "$nginx_enabled" || -f "$nginx_enabled" ]]; then
    rm -f "$nginx_enabled"
    removed=1
  fi
  if [[ -f "$nginx_avail" ]]; then
    rm -f "$nginx_avail"
    ok "已删除 Nginx 站点：${nginx_avail}"
    removed=1
  fi
  if [[ -f "$nginx_confd" ]]; then
    rm -f "$nginx_confd"
    ok "已删除 Nginx 站点：${nginx_confd}"
    removed=1
  fi
  if [[ "$removed" == "1" && "$proxy" == "nginx" && "$DRY_RUN" != "1" ]] && command -v nginx >/dev/null 2>&1; then
    nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
  fi
}

detect_public_ip() {
  local ip=""
  if command -v curl >/dev/null 2>&1; then
    ip="$(curl -fsS --max-time 3 https://api.ipify.org 2>/dev/null || true)"
  fi
  if [[ -z "$ip" ]]; then
    ip="<你的VPS公网IP>"
  fi
  printf "%s" "$ip"
}

print_firewall_guidance() {
  local remote_port="$1"
  echo ""
  printf "${C_BOLD}=== 防火墙与安全提醒（本脚本不会自动修改防火墙）===${C_RESET}\n"
  echo "  1. 请确认云厂商安全组与系统防火墙（ufw/firewalld）已放行："
  echo "     - 80/tcp  （HTTP / Let's Encrypt 证书签发与跳转）"
  echo "     - 443/tcp （HTTPS / WSS 远程访问入口）"
  echo "     - 22/tcp  （或你自定义的 SSH 端口）"
  echo "  2. 请【不要】对外放行 ${remote_port}/tcp（该端口仅监听在 127.0.0.1 回环地址）"
  if command -v ufw >/dev/null 2>&1; then
    local ufw_state
    ufw_state="$(ufw status 2>/dev/null | head -n 1 || true)"
    [[ -n "$ufw_state" ]] && echo "  当前 ufw 状态：${ufw_state}"
  fi
}

cmd_setup() {
  local name="default"
  local domain=""
  local proxy="caddy"
  local remote_port="13773"
  local ssh_user="t3tunnel"
  local create_user="yes"
  local tls_cert=""
  local tls_key=""
  local pubkey=""
  local pubkey_file=""
  local skip_install=0
  local non_interactive=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)            name="$2"; shift 2 ;;
      --domain)          domain="$2"; shift 2 ;;
      --proxy)           proxy="$2"; shift 2 ;;
      --remote-port)     remote_port="$2"; shift 2 ;;
      --ssh-user)        ssh_user="$2"; shift 2 ;;
      --create-user)     create_user="$2"; shift 2 ;;
      --tls-cert)        tls_cert="$2"; shift 2 ;;
      --tls-key)         tls_key="$2"; shift 2 ;;
      --pubkey)          pubkey="$2"; shift 2 ;;
      --pubkey-file)     pubkey_file="$2"; shift 2 ;;
      --skip-install)    skip_install=1; shift ;;
      --non-interactive) non_interactive=1; shift ;;
      --dry-run)         DRY_RUN=1; shift ;;
      -h|--help)         usage; exit 0 ;;
      *)                 die "未知参数：$1（运行 '$0 help' 查看用法）" ;;
    esac
  done

  require_root setup
  validate_profile_name "$name"

  # 若已有同名配置，载入作为交互默认值
  if load_profile "$name" 2>/dev/null; then
    [[ -z "$domain" ]] && domain="$DOMAIN"
    [[ "$proxy" == "caddy" && -n "$PROXY_TYPE" ]] && proxy="$PROXY_TYPE"
    [[ "$remote_port" == "13773" && -n "$REMOTE_PORT" ]] && remote_port="$REMOTE_PORT"
    [[ "$ssh_user" == "t3tunnel" && -n "$SSH_USER" ]] && ssh_user="$SSH_USER"
    [[ -n "$RESTRICTED_USER" ]] && create_user="$RESTRICTED_USER"
    [[ -z "$tls_cert" ]] && tls_cert="$TLS_CERT"
    [[ -z "$tls_key" ]] && tls_key="$TLS_KEY"
  fi

  if [[ "$non_interactive" == "0" ]]; then
    printf "${C_BOLD}=== T3CodeRelay VPS 端配置向导（Profile: %s）===${C_RESET}\n" "$name"
    domain="$(prompt_with_default "公网访问域名（如 t3.example.com）" "$domain")"
    proxy="$(prompt_with_default "反向代理类型（caddy / nginx）" "$proxy")"
    remote_port="$(prompt_with_default "VPS 回环隧道落点端口" "$remote_port")"
    create_user="$(prompt_with_default "是否创建专用受限 SSH 隧道用户？（yes / no）" "$create_user")"
    ssh_user="$(prompt_with_default "SSH 隧道用户名" "$ssh_user")"
    if [[ -z "$tls_cert" ]]; then
      tls_cert="$(prompt_with_default "自定义 TLS 证书路径（留空则自动签发 / 使用默认路径）" "")"
    fi
    if [[ -n "$tls_cert" && -z "$tls_key" ]]; then
      tls_key="$(prompt_with_default "自定义 TLS 私钥路径" "")"
    fi
  fi

  [[ -n "$domain" ]] || die "必须指定 --domain（例如：--domain t3.example.com）"
  validate_domain "$domain"
  validate_proxy "$proxy"
  validate_port "$remote_port"
  validate_ssh_user "$ssh_user"

  if [[ "$create_user" != "yes" && "$create_user" != "no" ]]; then
    die "--create-user 仅支持 yes 或 no"
  fi
  if [[ ( -n "$tls_cert" && -z "$tls_key" ) || ( -z "$tls_cert" && -n "$tls_key" ) ]]; then
    die "--tls-cert 与 --tls-key 必须成对提供"
  fi

  check_port_conflict "$name" "$remote_port" "$domain"

  if [[ -n "$pubkey_file" ]]; then
    [[ -f "$pubkey_file" ]] || die "找不到公钥文件：${pubkey_file}"
    pubkey="$(head -n 1 "$pubkey_file")"
  fi

  # 1. 创建/校验隧道用户
  ensure_tunnel_user "$ssh_user" "$create_user"

  # 2. 若提供了公钥则立即授权
  if [[ -n "$pubkey" ]]; then
    authorize_pubkey_for_user "$ssh_user" "$pubkey"
  fi

  # 3. 保存 Profile 配置
  save_profile "$name" "$domain" "$proxy" "$remote_port" "$ssh_user" "$create_user" "$tls_cert" "$tls_key"

  # 4. 生成并校验 sshd_config.d 配置
  rebuild_sshd_dropin 1

  # 5. 安装并写入反向代理配置
  if [[ "$proxy" == "caddy" ]]; then
    install_caddy_if_needed "$skip_install"
    write_caddy_site "$name" "$domain" "$remote_port" "$tls_cert" "$tls_key"
  else
    install_nginx_if_needed "$skip_install"
    write_nginx_site "$name" "$domain" "$remote_port" "$tls_cert" "$tls_key"
  fi

  print_firewall_guidance "$remote_port"

  local pub_ip
  if [[ "$DRY_RUN" == "1" ]]; then
    pub_ip="<你的VPS公网IP>"
  else
    pub_ip="$(detect_public_ip)"
  fi

  echo ""
  printf "${C_BOLD}=== 下一步：在本地 Mac 上运行 ===${C_RESET}\n"
  echo "  ./mac/t3code-relay.sh setup \\"
  echo "    --name ${name} \\"
  echo "    --vps-host ${pub_ip} \\"
  echo "    --vps-user ${ssh_user} \\"
  echo "    --remote-port ${remote_port} \\"
  echo "    --domain ${domain}"
  if [[ -z "$pubkey" ]]; then
    echo ""
    echo "  提示：Mac 端生成专用公钥后，可在本机运行以下命令完成授权："
    echo "  sudo $0 add-key --name ${name} --pubkey \"<粘贴 Mac 公钥>\""
  fi
}

cmd_add_key() {
  local name="default"
  local pubkey=""
  local pubkey_file=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)        name="$2"; shift 2 ;;
      --pubkey)      pubkey="$2"; shift 2 ;;
      --pubkey-file) pubkey_file="$2"; shift 2 ;;
      --dry-run)     DRY_RUN=1; shift ;;
      -h|--help)     usage; exit 0 ;;
      *)             die "未知参数：$1" ;;
    esac
  done

  require_root add-key
  validate_profile_name "$name"
  load_profile "$name" || die "未找到 Profile '${name}'，请先运行 setup"

  if [[ -n "$pubkey_file" ]]; then
    [[ -f "$pubkey_file" ]] || die "找不到公钥文件：${pubkey_file}"
    pubkey="$(head -n 1 "$pubkey_file")"
  elif [[ -z "$pubkey" ]]; then
    if [[ ! -t 0 ]]; then
      IFS= read -r pubkey || true
    else
      pubkey="$(prompt_with_default "请粘贴 Mac 端生成的 SSH 公钥内容（ssh-ed25519 ...）" "")"
    fi
  fi

  [[ -n "$pubkey" ]] || die "未提供 SSH 公钥"
  authorize_pubkey_for_user "$SSH_USER" "$pubkey"
}

cmd_list() {
  if [[ ! -d "$ETC_DIR" ]]; then
    info "尚未配置任何 Profile（目录 ${ETC_DIR} 不存在）"
    return 0
  fi
  local found=0 f
  printf "%-14s %-28s %-8s %-8s %-14s\n" "PROFILE" "DOMAIN" "PROXY" "PORT" "SSH_USER"
  printf "%-14s %-28s %-8s %-8s %-14s\n" "-------" "------" "-----" "----" "--------"
  for f in "$ETC_DIR"/*.env; do
    [[ -f "$f" ]] || continue
    found=1
    local p_name p_domain p_proxy p_port p_user
    p_name="$(awk -F'"' '/^PROFILE_NAME=/{print $2}' "$f")"
    p_domain="$(awk -F'"' '/^DOMAIN=/{print $2}' "$f")"
    p_proxy="$(awk -F'"' '/^PROXY_TYPE=/{print $2}' "$f")"
    p_port="$(awk -F'"' '/^REMOTE_PORT=/{print $2}' "$f")"
    p_user="$(awk -F'"' '/^SSH_USER=/{print $2}' "$f")"
    printf "%-14s %-28s %-8s %-8s %-14s\n" "$p_name" "$p_domain" "$p_proxy" "$p_port" "$p_user"
  done
  if [[ "$found" == "0" ]]; then
    info "尚未配置任何 Profile"
  fi
}

show_profile_status() {
  local name="$1"
  load_profile "$name" || die "未找到 Profile '${name}'"

  printf "${C_BOLD}--- Profile: %s ---${C_RESET}\n" "$PROFILE_NAME"
  echo "  公网域名    : https://${DOMAIN}"
  echo "  反向代理    : ${PROXY_TYPE}"
  echo "  远端回环端口: 127.0.0.1:${REMOTE_PORT}"
  echo "  SSH 隧道用户: ${SSH_USER}（受限专用用户=${RESTRICTED_USER}）"

  # 检查公钥数量
  if id "$SSH_USER" >/dev/null 2>&1; then
    local user_home auth_file key_count
    user_home="$(eval echo "~${SSH_USER}")"
    auth_file="${user_home}/.ssh/authorized_keys"
    if [[ -f "$auth_file" ]]; then
      key_count="$(grep -cvE '^[[:space:]]*(#|$)' "$auth_file" 2>/dev/null || echo 0)"
      echo "  已授权公钥数: ${key_count}"
    else
      echo "  已授权公钥数: 0"
    fi
  else
    warn "  SSH 用户 '${SSH_USER}' 不存在"
  fi

  # 检查隧道端口是否正在监听
  if command -v ss >/dev/null 2>&1; then
    if ss -tln 2>/dev/null | grep -Eq "127\.0\.0\.1:${REMOTE_PORT}[[:space:]]"; then
      ok "  隧道状态    : 已连接（127.0.0.1:${REMOTE_PORT} 正在监听）"
    else
      warn "  隧道状态    : 未连接（127.0.0.1:${REMOTE_PORT} 当前无监听，请检查 Mac 端隧道）"
    fi
  fi

  # 检查代理服务状态
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet "$PROXY_TYPE" 2>/dev/null; then
      ok "  代理服务    : ${PROXY_TYPE} 运行中"
    else
      warn "  代理服务    : ${PROXY_TYPE} 未运行"
    fi
  fi
}

cmd_status() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)    name="$2"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *)         die "未知参数：$1" ;;
    esac
  done

  if [[ -n "$name" ]]; then
    validate_profile_name "$name"
    show_profile_status "$name"
  else
    if [[ ! -d "$ETC_DIR" ]]; then
      info "尚未配置任何 Profile"
      return 0
    fi
    local f found=0
    for f in "$ETC_DIR"/*.env; do
      [[ -f "$f" ]] || continue
      found=1
      local p_name
      p_name="$(awk -F'"' '/^PROFILE_NAME=/{print $2}' "$f")"
      show_profile_status "$p_name"
      echo ""
    done
    if [[ "$found" == "0" ]]; then
      info "尚未配置任何 Profile"
    fi
  fi

  if [[ -f "$SSHD_DROPIN" ]]; then
    ok "sshd 保活与限制配置已生效：${SSHD_DROPIN}"
  else
    warn "未检测到 ${SSHD_DROPIN}"
  fi
}

cmd_uninstall() {
  local name="default"
  local remove_user=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)        name="$2"; shift 2 ;;
      --remove-user) remove_user=1; shift ;;
      --dry-run)     DRY_RUN=1; shift ;;
      -h|--help)     usage; exit 0 ;;
      *)             die "未知参数：$1" ;;
    esac
  done

  require_root uninstall
  validate_profile_name "$name"
  load_profile "$name" || die "未找到 Profile '${name}'"

  local target_user="$SSH_USER"
  local target_restricted="$RESTRICTED_USER"
  local target_proxy="$PROXY_TYPE"

  # 1. 删除反向代理站点
  remove_proxy_site "$name" "$target_proxy"

  # 2. 删除 Profile 配置文件
  rm -f "$(profile_env_path "$name")"
  ok "已删除 Profile 配置：${name}"

  # 3. 重建 sshd drop-in（若已无 Profile 则自动移除）
  rebuild_sshd_dropin 1

  # 4. 可选删除受限隧道用户（仅在无其他 Profile 复用时）
  if [[ "$remove_user" == "1" && "$target_restricted" == "yes" ]]; then
    local still_used=0 f
    if [[ -d "$ETC_DIR" ]]; then
      for f in "$ETC_DIR"/*.env; do
        [[ -f "$f" ]] || continue
        local other_user
        other_user="$(awk -F'"' '/^SSH_USER=/{print $2}' "$f")"
        if [[ "$other_user" == "$target_user" ]]; then
          still_used=1
          break
        fi
      done
    fi
    if [[ "$still_used" == "1" ]]; then
      info "用户 '${target_user}' 仍被其他 Profile 使用，已保留"
    elif [[ "$DRY_RUN" != "1" ]] && id "$target_user" >/dev/null 2>&1; then
      userdel -r "$target_user" 2>/dev/null || userdel "$target_user" || true
      ok "已删除受限隧道用户：${target_user}"
    fi
  fi

  ok "Profile '${name}' 卸载完成"
}

main() {
  local cmd="${1:-help}"
  shift || true
  case "$cmd" in
    setup)     cmd_setup "$@" ;;
    add-key)   cmd_add_key "$@" ;;
    status)    cmd_status "$@" ;;
    list)      cmd_list "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    -h|--help|help) usage ;;
    -v|--version)   echo "t3code-relay-vps v${VERSION}" ;;
    *)         die "未知子命令：'$cmd'（运行 '$0 help' 查看用法）" ;;
  esac
}

main "$@"
