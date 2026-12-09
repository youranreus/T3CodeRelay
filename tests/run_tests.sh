#!/usr/bin/env bash
# T3CodeRelay 本地离线自动化测试（兼容 Bash 3.2+）
# 全部在临时目录中执行，不会修改宿主机的任何真实配置。

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VPS_SCRIPT="${ROOT_DIR}/vps/t3code-relay-vps.sh"
MAC_SCRIPT="${ROOT_DIR}/mac/t3code-relay.sh"

TMP_ROOT="$(mktemp -d /tmp/t3code-relay-test.XXXXXX)"
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf "[PASS] %s\n" "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf "[FAIL] %s\n" "$1" >&2
}

assert_file_exists() {
  if [[ -f "$1" ]]; then
    pass "文件存在: $(basename "$1")"
  else
    fail "文件缺失: $1"
  fi
}

assert_file_missing() {
  if [[ ! -e "$1" ]]; then
    pass "文件已清理: $(basename "$1")"
  else
    fail "文件未被清理: $1"
  fi
}

assert_contains() {
  local file="$1"
  local pattern="$2"
  local desc="$3"
  if grep -Fq "$pattern" "$file"; then
    pass "$desc"
  else
    fail "$desc (未在 ${file} 中找到: ${pattern})"
  fi
}

echo "=== 1. Bash 语法检查 ==="
/bin/bash -n "$VPS_SCRIPT" && pass "vps/t3code-relay-vps.sh 语法通过 (Bash 3.2+)"
/bin/bash -n "$MAC_SCRIPT" && pass "mac/t3code-relay.sh 语法通过 (Bash 3.2+)"

echo ""
echo "=== 2. VPS 脚本测试（Caddy / Nginx / Multi-Profile / 冲突检测 / 卸载） ==="
export T3RELAY_ETC_DIR="${TMP_ROOT}/etc/t3code-relay"
export T3RELAY_CADDY_DIR="${TMP_ROOT}/etc/caddy"
export T3RELAY_NGINX_DIR="${TMP_ROOT}/etc/nginx"
export T3RELAY_SSHD_CONFIG="${TMP_ROOT}/etc/ssh/sshd_config"
export T3RELAY_SSHD_DROPIN="${TMP_ROOT}/etc/ssh/sshd_config.d/99-t3code-relay.conf"
export T3RELAY_DRY_RUN=1

mkdir -p "${TMP_ROOT}/etc/ssh" "${T3RELAY_NGINX_DIR}/sites-available" "${T3RELAY_NGINX_DIR}/sites-enabled"
echo "Include /etc/ssh/sshd_config.d/*.conf" > "$T3RELAY_SSHD_CONFIG"

# 2.1 默认 Profile (Caddy)
"$VPS_SCRIPT" setup \
  --domain t3.example.com \
  --proxy caddy \
  --remote-port 13773 \
  --skip-install \
  --non-interactive >/dev/null

assert_file_exists "${T3RELAY_ETC_DIR}/default.env"
assert_file_exists "${T3RELAY_CADDY_DIR}/conf.d/t3code-relay-default.caddy"
assert_contains "${T3RELAY_CADDY_DIR}/Caddyfile" "import ${T3RELAY_CADDY_DIR}/conf.d/*.caddy" "Caddyfile 自动引入 conf.d"
assert_contains "${T3RELAY_CADDY_DIR}/conf.d/t3code-relay-default.caddy" "reverse_proxy 127.0.0.1:13773" "Caddy 指向回环端口 13773"
assert_contains "${T3RELAY_CADDY_DIR}/conf.d/t3code-relay-default.caddy" "flush_interval -1" "Caddy 配置 WebSocket flush_interval"
assert_contains "$T3RELAY_SSHD_DROPIN" "ClientAliveInterval 15" "sshd 配置 ClientAliveInterval"
assert_contains "$T3RELAY_SSHD_DROPIN" "PermitListen 127.0.0.1:13773" "sshd 锁定受限用户监听端口 13773"

# 2.2 端口冲突检测（不同 Profile 试图复用 13773 应失败）
if "$VPS_SCRIPT" setup --name conflict --domain t3-c.example.com --remote-port 13773 --skip-install --non-interactive >/dev/null 2>&1; then
  fail "端口冲突检测未生效"
else
  pass "不同 Profile 端口冲突正确拦截"
fi

# 2.3 多 Profile (work + Nginx + 自定义 TLS 证书)
"$VPS_SCRIPT" setup \
  --name work \
  --domain t3-work.example.com \
  --proxy nginx \
  --remote-port 13774 \
  --tls-cert /etc/ssl/custom.pem \
  --tls-key /etc/ssl/custom.key \
  --skip-install \
  --non-interactive >/dev/null

assert_file_exists "${T3RELAY_NGINX_DIR}/sites-available/t3code-relay-work.conf"
assert_contains "${T3RELAY_NGINX_DIR}/sites-available/t3code-relay-work.conf" "proxy_pass http://127.0.0.1:13774;" "Nginx 指向回环端口 13774"
assert_contains "${T3RELAY_NGINX_DIR}/sites-available/t3code-relay-work.conf" "ssl_certificate     /etc/ssl/custom.pem;" "Nginx 使用自定义证书路径"
assert_contains "${T3RELAY_NGINX_DIR}/sites-available/t3code-relay-work.conf" "proxy_set_header Upgrade \$http_upgrade;" "Nginx 配置 WebSocket Upgrade"
assert_contains "$T3RELAY_SSHD_DROPIN" "127.0.0.1:13774" "多 Profile sshd PermitListen 包含 13774"

# 2.4 列表与卸载
list_out="$("$VPS_SCRIPT" list)"
printf "%s\n" "$list_out" | grep -Fq "t3-work.example.com" && pass "VPS list 正确显示多 Profile" || fail "VPS list 输出异常"

"$VPS_SCRIPT" uninstall --name work >/dev/null
assert_file_missing "${T3RELAY_NGINX_DIR}/sites-available/t3code-relay-work.conf"
assert_file_missing "${T3RELAY_ETC_DIR}/work.env"
assert_contains "$T3RELAY_SSHD_DROPIN" "PermitListen 127.0.0.1:13773" "卸载 work 后 sshd 仍保留 default 规则"

"$VPS_SCRIPT" uninstall --name default >/dev/null
assert_file_missing "${T3RELAY_CADDY_DIR}/conf.d/t3code-relay-default.caddy"
assert_file_missing "$T3RELAY_SSHD_DROPIN"

echo ""
echo "=== 3. Mac 脚本测试（setup / plist / pair 改写 / telemetry-off / install-cli / 卸载） ==="
export T3RELAY_CONFIG_DIR="${TMP_ROOT}/mac/config"
export T3RELAY_LAUNCH_AGENTS_DIR="${TMP_ROOT}/mac/LaunchAgents"
export T3RELAY_SSH_DIR="${TMP_ROOT}/mac/ssh"
export T3RELAY_LOG_DIR="${TMP_ROOT}/mac/logs"
export T3RELAY_ZSHRC_PATH="${TMP_ROOT}/mac/.zshrc"
export T3RELAY_BIN_DIR="${TMP_ROOT}/mac/bin"
export T3RELAY_DRY_RUN=1

"$MAC_SCRIPT" setup \
  --name default \
  --vps-host 203.0.113.10 \
  --vps-port 2222 \
  --vps-user t3tunnel \
  --domain t3.example.com \
  --local-port 3773 \
  --remote-port 13773 \
  --skip-preflight \
  --no-start \
  --non-interactive >/dev/null

assert_file_exists "${T3RELAY_CONFIG_DIR}/default.env"
assert_file_exists "${T3RELAY_SSH_DIR}/id_ed25519_t3code_relay_default"
assert_file_exists "${T3RELAY_SSH_DIR}/id_ed25519_t3code_relay_default.pub"
assert_file_exists "${T3RELAY_LAUNCH_AGENTS_DIR}/local.t3code-relay.default.plist"
assert_contains "${T3RELAY_LAUNCH_AGENTS_DIR}/local.t3code-relay.default.plist" "127.0.0.1:13773:127.0.0.1:3773" "LaunchAgent 包含正确端口转发参数"
assert_contains "${T3RELAY_LAUNCH_AGENTS_DIR}/local.t3code-relay.default.plist" "ServerAliveInterval=20" "LaunchAgent 包含 SSH 心跳保活"
assert_contains "${T3RELAY_LAUNCH_AGENTS_DIR}/local.t3code-relay.default.plist" "t3tunnel@203.0.113.10" "LaunchAgent 包含目标 VPS"

# 3.1 pair 公网域名改写测试
MOCK_T3="${TMP_ROOT}/mock-t3.sh"
cat > "$MOCK_T3" <<'EOF'
#!/usr/bin/env bash
echo "Pairing URL: http://127.0.0.1:3773/pair?code=TEST999"
echo "Alt URL: http://localhost:3773/pair?code=TEST999"
EOF
chmod +x "$MOCK_T3"

pair_out="$(T3RELAY_T3_BIN="$MOCK_T3" "$MAC_SCRIPT" pair --name default)"
if printf "%s\n" "$pair_out" | grep -Fq "https://t3.example.com/pair?code=TEST999"; then
  pass "pair 命令正确将本地地址改写为公网 HTTPS 域名"
else
  fail "pair 改写失败：$pair_out"
fi

# 3.2 telemetry-off 幂等写入测试
"$MAC_SCRIPT" telemetry-off >/dev/null
"$MAC_SCRIPT" telemetry-off >/dev/null
count_marker="$(grep -c "t3code-relay telemetry-off >>>" "$T3RELAY_ZSHRC_PATH")"
if [[ "$count_marker" -eq 1 ]]; then
  pass "telemetry-off 幂等写入验证通过（重复执行仅写入一次）"
else
  fail "telemetry-off 重复写入异常（count=${count_marker}）"
fi
assert_contains "$T3RELAY_ZSHRC_PATH" "export DO_NOT_TRACK=1" "写入 DO_NOT_TRACK=1"
assert_contains "$T3RELAY_ZSHRC_PATH" "export T3CODE_TELEMETRY_ENABLED=false" "写入 T3CODE_TELEMETRY_ENABLED=false"
assert_contains "$T3RELAY_ZSHRC_PATH" "export T3CODE_OTEL_SDK_DISABLED=true" "写入 T3CODE_OTEL_SDK_DISABLED=true"

# 3.3 install-cli 测试
"$MAC_SCRIPT" install-cli >/dev/null
if [[ -L "${T3RELAY_BIN_DIR}/t3code-relay" ]]; then
  pass "install-cli 正确创建全局软链接"
else
  fail "install-cli 未创建软链接"
fi

# 3.4 卸载与密钥清理测试
"$MAC_SCRIPT" uninstall --name default --remove-key >/dev/null
assert_file_missing "${T3RELAY_LAUNCH_AGENTS_DIR}/local.t3code-relay.default.plist"
assert_file_missing "${T3RELAY_CONFIG_DIR}/default.env"
assert_file_missing "${T3RELAY_SSH_DIR}/id_ed25519_t3code_relay_default"

echo ""
echo "=== 测试汇总：通过 ${PASS_COUNT} 项，失败 ${FAIL_COUNT} 项 ==="
if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
