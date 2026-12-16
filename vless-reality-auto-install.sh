#!/usr/bin/env bash
set -Eeuo pipefail

# VLESS + REALITY + Vision installer for Debian/Ubuntu systemd VPS.
# Owns only its tagged Xray inbounds, its block-cn outbound/rules and its iptables chain.

XRAY_INSTALLER_URL="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
XRAY_BIN="/usr/local/bin/xray"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
XRAY_ASSET_DIR="/usr/local/share/xray"
XRAY_MIN_VERSION="26.9.8"
REALITY_MIN_CLIENT_VERSION="26.3.27"

STATE_DIR="/root/vless-reality"
STATE_FILE="${STATE_DIR}/state.json"
SHARE_DIR="${STATE_DIR}/share"
BACKUP_ROOT="${STATE_DIR}/backups"

FW_SCRIPT="/usr/local/sbin/vless-reality-firewall"
FW_UNIT="/etc/systemd/system/vless-reality-firewall.service"
UPDATE_SCRIPT="/usr/local/sbin/vless-reality-xray-update"
UPDATE_SERVICE="/etc/systemd/system/vless-reality-xray-update.service"
UPDATE_TIMER="/etc/systemd/system/vless-reality-xray-update.timer"

NGINX_CONF="/etc/nginx/conf.d/vless-reality-fallback.conf"
ACME_HTTP_CONF="/etc/nginx/conf.d/vless-reality-acme-http.conf"
NGINX_ROOT="/var/www/vless-reality"
NGINX_SSL_ROOT="/etc/nginx/ssl/vless-reality"
ACME_HOME="/root/.acme.sh"

SSH_PORT=10085
VLESS_PORT=443
TAG4="vless-reality-v4-in"
TAG6="vless-reality-v6-in"
TMP_DIR=""
BACKUP_DIR=""
XRAY_TX_ACTIVE=0
XRAY_TX_COMMITTED=0
XRAY_WAS_ACTIVE=0

log()  { printf '\033[32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[31m[ERROR]\033[0m %s\n' "$*" >&2; }
fail() { err "$*"; exit 1; }

ask() {
    local prompt="$1" default="${2:-}" answer
    if [[ -n "$default" ]]; then
        read -r -p "$prompt [$default]: " answer </dev/tty
        printf '%s' "${answer:-$default}"
    else
        read -r -p "$prompt: " answer </dev/tty
        printf '%s' "$answer"
    fi
}

valid_domain() {
    python3 - "$1" <<'PY'
import re,sys
s=sys.argv[1].strip().rstrip('.')
if not s or len(s)>253: raise SystemExit(1)
try: s=s.encode('idna').decode('ascii')
except Exception: raise SystemExit(1)
r=re.compile(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$')
if len(s.split('.'))<2 or any(not r.fullmatch(x) for x in s.split('.')): raise SystemExit(1)
PY
}

valid_ip() {
    python3 - "$1" "$2" <<'PY'
import ipaddress,sys
try: address=ipaddress.ip_address(sys.argv[1])
except ValueError: raise SystemExit(1)
if address.version != int(sys.argv[2]) or not address.is_global: raise SystemExit(1)
PY
}

version_at_least() {
    python3 - "$1" "$2" <<'PY'
import re,sys
def parse(value):
    match=re.search(r'(\d+)\.(\d+)\.(\d+)',value)
    if not match: raise ValueError(value)
    return tuple(map(int,match.groups()))
try:
    current=parse(sys.argv[1]); required=parse(sys.argv[2])
except ValueError:
    print('无法识别 Xray 版本：'+sys.argv[1],file=sys.stderr)
    raise SystemExit(2)
raise SystemExit(0 if current >= required else 1)
PY
}

# Capture the full output before selecting the first line. Do not pipe Xray to head:
# this script uses pipefail, and head can close the pipe early (SIGPIPE).
xray_version_line() {
    local output
    output="$("$XRAY_BIN" version 2>&1)" || return 1
    printf '%s' "${output%%$'\n'*}"
}

prune_backup_dirs() {
    local pattern="$1" keep="${2:-8}" path
    local -a old_dirs=()
    mapfile -t old_dirs < <(
        find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name "$pattern" \
            -printf '%T@ %p\n' | sort -nr | awk -v keep="$keep" 'NR > keep { sub(/^[^ ]+ /, ""); print }'
    )
    for path in "${old_dirs[@]}"; do
        [[ "$path" == "$BACKUP_ROOT/"* ]] && rm -rf -- "$path"
    done
}

restore_xray_transaction() {
    [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] || return 0
    err 'Xray 安装事务未完成，正在恢复原有二进制、配置和 Geo 数据。'

    if [[ -s "$BACKUP_DIR/xray.before" ]]; then
        install -m 755 "$BACKUP_DIR/xray.before" "$XRAY_BIN"
    elif [[ -f "$BACKUP_DIR/xray.was_absent" ]]; then
        rm -f "$XRAY_BIN"
    fi

    if [[ -s "$BACKUP_DIR/config.json.before" ]]; then
        install -D -o root -g "$(getent group xray | cut -d: -f1)" -m 0640 \
            "$BACKUP_DIR/config.json.before" "$XRAY_CONFIG" 2>/dev/null \
            || cp -a "$BACKUP_DIR/config.json.before" "$XRAY_CONFIG"
    elif [[ -f "$BACKUP_DIR/config.was_absent" ]]; then
        rm -f "$XRAY_CONFIG"
    fi

    mkdir -p "$XRAY_ASSET_DIR"
    local data_file
    for data_file in geoip.dat geosite.dat; do
        if [[ -s "$BACKUP_DIR/$data_file.before" ]]; then
            cp -a "$BACKUP_DIR/$data_file.before" "$XRAY_ASSET_DIR/$data_file"
        elif [[ -f "$BACKUP_DIR/$data_file.was_absent" ]]; then
            rm -f "$XRAY_ASSET_DIR/$data_file"
        fi
    done

    systemctl daemon-reload >/dev/null 2>&1 || true
    if [[ "$XRAY_WAS_ACTIVE" == 1 ]]; then
        systemctl restart xray.service >/dev/null 2>&1 || true
    else
        systemctl stop xray.service >/dev/null 2>&1 || true
    fi
}

finish() {
    local rc=$?
    trap - EXIT
    if [[ "$rc" -ne 0 && "$XRAY_TX_ACTIVE" == 1 && "$XRAY_TX_COMMITTED" == 0 ]]; then
        restore_xray_transaction || true
    fi
    [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"
    exit "$rc"
}
trap finish EXIT

[[ $EUID -eq 0 ]] || fail '请使用 root 运行。'
[[ -r /dev/tty && -w /dev/tty ]] || fail '需要交互式 SSH 终端。'
[[ -r /etc/os-release ]] || fail '无法识别系统。'
# shellcheck disable=SC1091
source /etc/os-release
case "${ID:-}" in debian|ubuntu) ;; *) fail '仅支持 Debian / Ubuntu。' ;; esac
command -v systemctl >/dev/null 2>&1 || fail '需要 systemd。'
case "$(uname -m)" in x86_64|aarch64|arm64) ;; *) fail "不支持架构：$(uname -m)" ;; esac

mkdir -p "$STATE_DIR" "$SHARE_DIR" "$BACKUP_ROOT"
chmod 700 "$STATE_DIR" "$SHARE_DIR" "$BACKUP_ROOT"
TMP_DIR="$(mktemp -d /tmp/vless-reality.XXXXXX)"

cat <<EOF
============================================================
 VLESS + REALITY + Vision 自动安装 / 增量配置
============================================================
固定参数：TCP ${VLESS_PORT} / VLESS + REALITY + Vision
客户端连接地址：VPS 公网 IP；SNI：你自己的 CF 二级域名
REALITY target：127.0.0.1:8443（本机 Nginx TLS 网站）
SSH 防火墙放行：TCP ${SSH_PORT}（不会修改 sshd 配置）
Let's Encrypt HTTP-01 自动申请/续期证书；需要开放 TCP 80，不需要 Cloudflare API Token。
Nginx ACME 验证站点监听 TCP 80；TLS 回落网站只监听 127.0.0.1:8443。
UDP ${VLESS_PORT} 完全不处理，不检查、不开放、不关闭、不修改。
只管理本脚本自己的 Xray inbound tag、block-cn 路由和 iptables chain。
不配置 SOCKS5 住宅落地或上游代理；默认 direct 出站（保留现有出站/路由）。
中国大陆目的地址拦截：仅作用于本脚本管理的 VLESS 入站。
============================================================
EOF

log '安装基础依赖...'
export DEBIAN_FRONTEND=noninteractive
apt-get update
NGINX_WAS_INSTALLED=0
if command -v nginx >/dev/null 2>&1; then NGINX_WAS_INSTALLED=1; fi
apt-get install -y curl ca-certificates openssl python3 iproute2 iptables qrencode util-linux cron
unset DEBIAN_FRONTEND
systemctl enable --now cron.service

# Discover public addresses. This checks no UDP ports.
SERVER_IPV4="$(curl -4fsS --connect-timeout 5 --max-time 10 https://api.ipify.org 2>/dev/null || true)"
SERVER_IPV6="$(curl -6fsS --connect-timeout 5 --max-time 10 https://api64.ipify.org 2>/dev/null || true)"
[[ -n "$SERVER_IPV4" ]] && log "检测到 IPv4：$SERVER_IPV4" || warn '未检测到 IPv4。'
[[ -n "$SERVER_IPV6" ]] && log "检测到 IPv6：$SERVER_IPV6" || warn '未检测到 IPv6。'

cat <<'EOF'
选择本次需要配置的监听地址族：
  1) IPv4
  2) IPv6
  3) IPv4 + IPv6 双栈
EOF
DEFAULT_FAMILY=3
[[ -n "$SERVER_IPV4" && -z "$SERVER_IPV6" ]] && DEFAULT_FAMILY=1
[[ -z "$SERVER_IPV4" && -n "$SERVER_IPV6" ]] && DEFAULT_FAMILY=2
FAMILY="$(ask '选择 1/2/3' "$DEFAULT_FAMILY")"
case "$FAMILY" in 1|2|3) ;; *) fail '只能选择 1、2 或 3。' ;; esac
if [[ "$FAMILY" == 1 || "$FAMILY" == 3 ]]; then
    SERVER_IPV4="$(ask '确认 VPS 公网 IPv4' "${SERVER_IPV4:-}")"
    valid_ip "$SERVER_IPV4" 4 || fail 'IPv4 地址无效。'
fi
if [[ "$FAMILY" == 2 || "$FAMILY" == 3 ]]; then
    SERVER_IPV6="$(ask '确认 VPS 公网 IPv6' "${SERVER_IPV6:-}")"
    valid_ip "$SERVER_IPV6" 6 || fail 'IPv6 地址无效。'
fi

cat <<'EOF'
输入本台 VPS 的自有连接域名，例如 a.abc.com。
Cloudflare DNS 使用 DNS only（灰云），A/AAAA 指向本台 VPS。
此域名同时作为客户端 SNI、REALITY serverNames 和本机网站证书域名。
EOF
CONNECT_DOMAIN="$(ask '输入本台 VPS 的 CF 二级域名/连接域名')"
CONNECT_DOMAIN="${CONNECT_DOMAIN,,}"
CONNECT_DOMAIN="${CONNECT_DOMAIN%.}"
valid_domain "$CONNECT_DOMAIN" || fail '连接域名格式不正确。'
CONNECT_DOMAIN="$(python3 - "$CONNECT_DOMAIN" <<'PY'
import sys
print(sys.argv[1].encode('idna').decode('ascii').lower())
PY
)"
REALITY_SNI="$CONNECT_DOMAIN"
REALITY_TARGET='127.0.0.1:8443'

log '检查自有连接域名的 DNS 指向...'
python3 - "$CONNECT_DOMAIN" "$FAMILY" "${SERVER_IPV4:-}" "${SERVER_IPV6:-}" <<'PY'
import socket,sys
name,family,ip4,ip6=sys.argv[1:]
def resolve(af):
    try:
        return sorted({item[4][0].split('%')[0] for item in socket.getaddrinfo(name,None,af,socket.SOCK_STREAM)})
    except OSError:
        return []
a=resolve(socket.AF_INET); aaaa=resolve(socket.AF_INET6)
print('A:',', '.join(a) if a else '无')
print('AAAA:',', '.join(aaaa) if aaaa else '无')
errors=[]
if family in ('1','3') and ip4 not in a: errors.append('A 记录未包含当前 VPS IPv4')
if family in ('2','3') and ip6 not in aaaa: errors.append('AAAA 记录未包含当前 VPS IPv6')
if family=='1' and aaaa: errors.append('IPv4-only 模式检测到 AAAA，请删除错误 AAAA 或选择双栈')
if family=='2' and a: errors.append('IPv6-only 模式检测到 A，请删除错误 A 或选择双栈')
if errors:
    print('；'.join(errors),file=sys.stderr)
    raise SystemExit(1)
PY

# Check TCP/443 only. UDP/443 is deliberately never queried or modified.
TCP443_LISTENERS="$(ss -H -ltnp 2>/dev/null | awk '$4 ~ /:443$/')"
if [[ -n "$TCP443_LISTENERS" ]]; then
    printf '%s\n' "$TCP443_LISTENERS"
    if printf '%s\n' "$TCP443_LISTENERS" | grep -v 'users:(("xray"' | grep -q . \
        || [[ ! -f "$XRAY_CONFIG" ]] \
        || ! python3 - "$XRAY_CONFIG" "$TAG4" "$TAG6" <<'PYPORT'
import json,sys
try: config=json.load(open(sys.argv[1]))
except Exception: raise SystemExit(1)
raise SystemExit(0 if any(isinstance(x,dict) and x.get('tag') in sys.argv[2:] for x in config.get('inbounds',[])) else 1)
PYPORT
    then
        fail 'TCP 443 已被非本脚本管理的服务占用。为避免影响现有服务，停止安装。'
    fi
    log 'TCP 443 由现有 Xray 管理入站监听，按增量更新模式继续。'
fi
if ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -Eq '(^|\]):10085$|:10085$'; then
    log '检测到 TCP 10085 正在监听。'
else
    warn '未检测到 TCP 10085 监听；脚本只放行防火墙，不会更改 SSH 配置。'
fi

# Check local Nginx fallback port and managed config ownership.
FALLBACK_LISTENERS="$(ss -H -ltnp 2>/dev/null | awk '$4 ~ /:8443$/')"
if [[ -n "$FALLBACK_LISTENERS" ]]; then
    if ! printf '%s\n' "$FALLBACK_LISTENERS" | grep -q 'users:(("nginx"' \
        || [[ ! -f "$NGINX_CONF" ]] \
        || ! grep -q 'Managed by vless-reality-auto-install' "$NGINX_CONF"; then
        printf '%s\n' "$FALLBACK_LISTENERS" >&2
        fail '本机 TCP 8443 已被其他服务占用；为避免影响现有服务，停止安装。'
    fi
fi
for managed_conf in "$NGINX_CONF" "$ACME_HTTP_CONF"; do
    if [[ -e "$managed_conf" ]] && ! grep -q 'Managed by vless-reality-auto-install' "$managed_conf"; then
        fail "$managed_conf 已存在且不是本脚本创建，拒绝覆盖。"
    fi
done
TCP80_LISTENERS="$(ss -H -ltnp 2>/dev/null | awk '$4 ~ /:80$/')"
if [[ -n "$TCP80_LISTENERS" ]] && printf '%s\n' "$TCP80_LISTENERS" | grep -v 'users:(("nginx"' | grep -q .; then
    printf '%s\n' "$TCP80_LISTENERS" >&2
    fail 'TCP 80 已被非 Nginx 服务占用。HTTP-01 证书验证需要 Nginx 使用 TCP 80。'
fi

if [[ "$NGINX_WAS_INSTALLED" == 0 ]]; then
    log '安装 Nginx（仅用于本机 TLS 回落网站）...'
    apt-get install -y nginx
    # On a fresh Nginx install, remove only the package default site.
    systemctl disable --now nginx.service >/dev/null 2>&1 || true
    rm -f /etc/nginx/sites-enabled/default
fi

ACME_BIN="$ACME_HOME/acme.sh"
ACME_EMAIL="$(ask 'Let’s Encrypt 通知邮箱（可留空）' '')"
if [[ ! -x "$ACME_BIN" ]]; then
    log '安装 acme.sh（HTTP-01，不需要 Cloudflare API Token）...'
    curl -fL --retry 3 --connect-timeout 10 https://get.acme.sh -o "$TMP_DIR/acme-install.sh"
    if [[ -n "$ACME_EMAIL" ]]; then
        bash "$TMP_DIR/acme-install.sh" email="$ACME_EMAIL"
    else
        bash "$TMP_DIR/acme-install.sh"
    fi
fi
[[ -x "$ACME_BIN" ]] || fail 'acme.sh 安装失败。'

# HTTP-01 challenge only; other paths return 404.
HTTP_LISTEN_LINES=''
if [[ "$FAMILY" == 1 || "$FAMILY" == 3 ]]; then HTTP_LISTEN_LINES+=$'    listen 0.0.0.0:80;\n'; fi
if [[ "$FAMILY" == 2 || "$FAMILY" == 3 ]]; then HTTP_LISTEN_LINES+=$'    listen [::]:80;\n'; fi
install -d -m 755 "$NGINX_ROOT/.well-known/acme-challenge"
cat > "$ACME_HTTP_CONF" <<NGINXHTTP
# Managed by vless-reality-auto-install. Do not edit manually.
server {
${HTTP_LISTEN_LINES}    server_name ${CONNECT_DOMAIN};
    location ^~ /.well-known/acme-challenge/ {
        root ${NGINX_ROOT};
        default_type text/plain;
        try_files \$uri =404;
    }
    location / { return 404; }
}
NGINXHTTP
chmod 644 "$ACME_HTTP_CONF"
nginx -t || fail 'Nginx HTTP-01 验证站点配置测试失败。'
systemctl enable --now nginx.service
systemctl reload nginx.service
systemctl is-active --quiet nginx.service || fail 'Nginx 服务未处于 active 状态。'

ACME_DOMAIN_DIR="$ACME_HOME/${CONNECT_DOMAIN}_ecc"
ACME_DOMAIN_CONF="$ACME_DOMAIN_DIR/${CONNECT_DOMAIN}.conf"
ACME_DOMAIN_CERT="$ACME_DOMAIN_DIR/fullchain.cer"
ACME_DOMAIN_KEY="$ACME_DOMAIN_DIR/${CONNECT_DOMAIN}.key"
if [[ -s "$ACME_DOMAIN_CONF" ]] && grep -Fq "Le_Webroot='$NGINX_ROOT'" "$ACME_DOMAIN_CONF" \
    && [[ -s "$ACME_DOMAIN_CERT" && -s "$ACME_DOMAIN_KEY" ]]; then
    log '发现此域名已有 HTTP-01 webroot 证书配置，检查/续期证书...'
    if "$ACME_BIN" --renew -d "$CONNECT_DOMAIN" --ecc; then
        :
    else
        acme_rc=$?
        [[ "$acme_rc" -eq 2 ]] || fail '证书续期失败；请检查 TCP 80、安全组及域名 A/AAAA 解析。'
    fi
else
    if [[ -f "$ACME_DOMAIN_CONF" ]]; then
        warn '发现该域名已有其他或未完成的 ACME 配置；本次使用 HTTP-01 webroot 重新签发。'
        "$ACME_BIN" --issue --force --server letsencrypt --webroot "$NGINX_ROOT" -d "$CONNECT_DOMAIN" --keylength ec-384 \
            || fail 'HTTP-01 证书签发失败；请检查 TCP 80、安全组及域名解析。'
    else
        log '通过 HTTP-01 webroot 签发 ECDSA P-384 证书...'
        "$ACME_BIN" --issue --server letsencrypt --webroot "$NGINX_ROOT" -d "$CONNECT_DOMAIN" --keylength ec-384 \
            || fail '证书签发失败；请检查 TCP 80、安全组及域名 A/AAAA 解析。'
    fi
fi
chmod 700 "$ACME_HOME"
[[ -f "$ACME_HOME/account.conf" ]] && chmod 600 "$ACME_HOME/account.conf"
find "$ACME_HOME" -maxdepth 2 -type f -name '*.conf' -exec chmod 600 {} + 2>/dev/null || true

CERT_DIR="$NGINX_SSL_ROOT/$CONNECT_DOMAIN"
install -d -m 700 "$CERT_DIR"
install -d -m 755 "$NGINX_ROOT"
"$ACME_BIN" --install-cert -d "$CONNECT_DOMAIN" --ecc \
    --key-file "$CERT_DIR/privkey.pem" \
    --fullchain-file "$CERT_DIR/fullchain.pem" \
    || fail '证书部署到 Nginx 目录失败。'
chmod 600 "$CERT_DIR/privkey.pem"
chmod 644 "$CERT_DIR/fullchain.pem"

# Create a default homepage once; preserve customized content on reruns.
if [[ ! -e "$NGINX_ROOT/index.html" ]]; then
    cat > "$NGINX_ROOT/index.html" <<'HTML'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Welcome</title>
<style>body{font:16px/1.6 system-ui,sans-serif;margin:10vh auto;max-width:720px;padding:0 24px;color:#202124}h1{font-weight:500}p{color:#5f6368}</style></head>
<body><h1>Welcome</h1><p>The requested site is available.</p></body></html>
HTML
    chmod 644 "$NGINX_ROOT/index.html"
else
    log '保留现有回落网站首页，不覆盖自定义网页内容。'
fi
if [[ -f "$NGINX_CONF" ]]; then
    cp -a "$NGINX_CONF" "$BACKUP_ROOT/nginx-fallback-pre-$(date +%Y%m%d-%H%M%S).conf"
fi
cat > "$NGINX_CONF" <<NGINX
# Managed by vless-reality-auto-install. Do not edit manually.
# Loopback only: never expose this fallback listener on a public interface.
server {
    listen 127.0.0.1:8443 ssl default_server;
    server_name _;
    ssl_certificate     ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    server_tokens off;
    access_log off;
    if (\$ssl_server_name != "${CONNECT_DOMAIN}") { return 444; }
    root ${NGINX_ROOT};
    index index.html;
    location / { try_files \$uri \$uri/ =404; }
}
NGINX
chmod 644 "$NGINX_CONF"
nginx -t || fail 'Nginx 配置测试失败；请检查 Nginx 现有配置和证书文件。'
systemctl enable --now nginx.service
systemctl reload nginx.service
systemctl is-active --quiet nginx.service || fail 'Nginx 服务未处于 active 状态。'
"$ACME_BIN" --install-cert -d "$CONNECT_DOMAIN" --ecc \
    --key-file "$CERT_DIR/privkey.pem" \
    --fullchain-file "$CERT_DIR/fullchain.pem" \
    --reloadcmd 'systemctl reload nginx.service' \
    || fail '设置证书自动部署/续期 reload hook 失败。'
chmod 600 "$CERT_DIR/privkey.pem"
chmod 644 "$CERT_DIR/fullchain.pem"
curl -fsS --connect-timeout 5 --max-time 10 --resolve "${CONNECT_DOMAIN}:8443:127.0.0.1" \
    "https://${CONNECT_DOMAIN}:8443/" -o /dev/null \
    || fail '本机 TLS 回落网站自检失败（证书/SNI/监听端口）。'
log "本机 TLS 回落网站正常：127.0.0.1:8443；证书域名：$CONNECT_DOMAIN"

# Begin an Xray install/update transaction. Existing files are restored on failure.
BACKUP_DIR="$(mktemp -d "$BACKUP_ROOT/install-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
chmod 700 "$BACKUP_DIR"
if [[ -x "$XRAY_BIN" ]]; then cp -a "$XRAY_BIN" "$BACKUP_DIR/xray.before"; else : > "$BACKUP_DIR/xray.was_absent"; fi
if [[ -f "$XRAY_CONFIG" ]]; then cp -a "$XRAY_CONFIG" "$BACKUP_DIR/config.json.before"; else : > "$BACKUP_DIR/config.was_absent"; fi
for data_file in geoip.dat geosite.dat; do
    if [[ -s "$XRAY_ASSET_DIR/$data_file" ]]; then cp -a "$XRAY_ASSET_DIR/$data_file" "$BACKUP_DIR/$data_file.before"; else : > "$BACKUP_DIR/$data_file.was_absent"; fi
done
if systemctl is-active --quiet xray.service 2>/dev/null; then XRAY_WAS_ACTIVE=1; fi
XRAY_TX_ACTIVE=1

curl -fL --retry 3 --connect-timeout 10 "$XRAY_INSTALLER_URL" -o "$TMP_DIR/install-release.sh"
chmod 700 "$TMP_DIR/install-release.sh"
log '安装/升级 Xray-core（暂不重启，待正式配置写入后启动）...'
if [[ -x "$XRAY_BIN" && -f /etc/systemd/system/xray.service ]]; then
    # Existing standard service: avoid stopping/restarting a running instance here.
    if ! bash "$TMP_DIR/install-release.sh" install --no-update-service --manually-restart-later; then
        fail '官方 Xray 安装器执行失败；将恢复已有 Xray 文件。'
    fi
elif [[ -x "$XRAY_BIN" ]]; then
    # Binary exists but the standard service unit is missing. Reinstall the
    # current core so the official installer recreates its service unit.
    if ! bash "$TMP_DIR/install-release.sh" install --reinstall --no-update-service; then
        fail 'Xray 服务文件补齐失败；将恢复已有 Xray 文件。'
    fi
else
    # First install. The official installer starts the new service even when
    # --manually-restart-later is supplied, so stop that fresh default instance
    # immediately; the final managed config is installed before Xray is started.
    if ! bash "$TMP_DIR/install-release.sh" install --no-update-service; then
        fail '官方 Xray 首次安装失败；将恢复已有 Xray 文件。'
    fi
fi
[[ -x "$XRAY_BIN" ]] || fail 'Xray 安装后未找到 /usr/local/bin/xray。'
if [[ "$XRAY_WAS_ACTIVE" != 1 ]]; then
    systemctl stop xray.service >/dev/null 2>&1 || true
fi

# Restore the previous user config if the installer created/replaced it.
if [[ -s "$BACKUP_DIR/config.json.before" ]]; then
    cp -a "$BACKUP_DIR/config.json.before" "$XRAY_CONFIG"
fi

XRAY_VERSION_LINE="$(xray_version_line)" || fail '读取 Xray 版本失败。'
if ! version_at_least "$XRAY_VERSION_LINE" "$XRAY_MIN_VERSION"; then
    log "当前 Xray 低于 ${XRAY_MIN_VERSION}，再次调用官方安装器安装最新正式版..."
    bash "$TMP_DIR/install-release.sh" install --no-update-service --manually-restart-later \
        || fail '升级 Xray 失败。'
    XRAY_VERSION_LINE="$(xray_version_line)" || fail '升级后读取 Xray 版本失败。'
fi
version_at_least "$XRAY_VERSION_LINE" "$XRAY_MIN_VERSION" \
    || fail "Xray 版本低于 ${XRAY_MIN_VERSION} 或无法识别，拒绝继续。"
log "Xray：$XRAY_VERSION_LINE"

# Upgrade from bundled GeoIP Lite / GeoSite Standard to official full / expanded data.
mkdir -p "$XRAY_ASSET_DIR"
log '更新 Xray GeoIP Full / GeoSite Expanded 数据...'
if ! bash "$TMP_DIR/install-release.sh" update-geodata; then
    fail 'Xray Geo 数据更新失败；将恢复旧 Xray 文件和 Geo 数据。'
fi
[[ -s "$XRAY_ASSET_DIR/geoip.dat" ]] || fail '缺少 geoip.dat，无法启用中国大陆 IP 拦截。'
[[ -s "$XRAY_ASSET_DIR/geosite.dat" ]] || fail '缺少 geosite.dat，无法启用中国大陆域名拦截。'
chown xray:xray "$XRAY_ASSET_DIR/geoip.dat" "$XRAY_ASSET_DIR/geosite.dat"
chmod 644 "$XRAY_ASSET_DIR/geoip.dat" "$XRAY_ASSET_DIR/geosite.dat"
log 'GeoIP / GeoSite 数据库检查通过。'

# Load or create persistent identity. Existing UUIDs, keys and shortId are retained.
if [[ -s "$STATE_FILE" ]]; then
    log '读取已有密钥与客户端 UUID；不会重新生成或丢弃已有账号。'
    python3 - "$STATE_FILE" <<'PY'
import json,sys
state=json.load(open(sys.argv[1]))
for key in ('privateKey','publicKey','shortId','clients'):
    if key not in state: raise SystemExit('state.json 缺少字段：'+key)
if not isinstance(state['clients'],list): raise SystemExit('state.json clients 格式错误')
PY
else
    if [[ -f "$XRAY_CONFIG" ]] && python3 - "$XRAY_CONFIG" "$TAG4" "$TAG6" <<'PYCHK'
import json,sys
try: config=json.load(open(sys.argv[1]))
except Exception: raise SystemExit(1)
raise SystemExit(0 if any(isinstance(x,dict) and x.get('tag') in sys.argv[2:] for x in config.get('inbounds',[])) else 1)
PYCHK
    then
        fail '发现已有同名 VLESS/REALITY 入站，但缺少本脚本的 state.json。为避免覆盖旧 UUID/密钥，停止操作。'
    fi
    log '首次生成 REALITY X25519 密钥与 shortId...'
    "$XRAY_BIN" x25519 > "$TMP_DIR/x25519.txt" 2>&1 \
        || { cat "$TMP_DIR/x25519.txt" >&2; fail 'xray x25519 执行失败。'; }
    python3 - "$TMP_DIR/x25519.txt" "$STATE_FILE" <<'PY'
import json,re,secrets,sys
content=open(sys.argv[1],encoding='utf-8',errors='replace').read()
values={}; labels=[]
for line in content.splitlines():
    if ':' not in line: continue
    label,value=line.split(':',1)
    normalized=re.sub(r'[^a-z]','',label.strip().lower())
    value=value.strip()
    if not value: continue
    labels.append(normalized)
    if normalized in ('privatekey','private'):
        values['privateKey']=value
    elif normalized in ('password','passwordpublickey','publickey','public') or normalized.startswith('password'):
        values['publicKey']=value
if not values.get('privateKey') or not values.get('publicKey'):
    detected=', '.join(labels) if labels else '无可识别字段'
    raise SystemExit(f'无法解析 xray x25519 密钥输出；识别到的字段：{detected}。请勿公开粘贴密钥内容。')
values.update(shortId=secrets.token_hex(8),clients=[])
with open(sys.argv[2],'w') as handle:
    json.dump(values,handle,indent=2)
    handle.write('\n')
PY
    chmod 600 "$STATE_FILE"
fi

# Reconcile existing VLESS clients from our managed inbounds into state.json.
if [[ -f "$XRAY_CONFIG" ]]; then
python3 - "$XRAY_CONFIG" "$STATE_FILE" "$TAG4" "$TAG6" <<'PYRECON'
import json,sys
config_path,state_path,*tags=sys.argv[1:]
try: config=json.load(open(config_path))
except Exception: raise SystemExit(0)
state=json.load(open(state_path)); known={item.get('id') for item in state['clients']}
for inbound in config.get('inbounds',[]):
    if not isinstance(inbound,dict) or inbound.get('tag') not in tags: continue
    reality=inbound.get('streamSettings',{}).get('realitySettings',{})
    if reality.get('privateKey') and reality['privateKey'] != state['privateKey']:
        raise SystemExit('现有受管入站 REALITY privateKey 与 state.json 不一致；为避免更换节点身份，停止操作。')
    if reality.get('shortIds') and state['shortId'] not in reality['shortIds']:
        raise SystemExit('现有受管入站 shortIds 与 state.json 不一致；为避免更换节点身份，停止操作。')
    for client in inbound.get('settings',{}).get('clients',[]):
        uid=client.get('id')
        if uid and uid not in known:
            number=len(state['clients'])+1
            email=client.get('email',f'imported-{number}@vless.local')
            state['clients'].append({'id':uid,'email':email,'remark':email})
            known.add(uid)
with open(state_path,'w') as handle:
    json.dump(state,handle,indent=2)
    handle.write('\n')
PYRECON
fi

CLIENT_COUNT="$(ask '当前 VPS 需要的客户端 UUID 总数（1–100；已有账号会保留）' '1')"
[[ "$CLIENT_COUNT" =~ ^[0-9]+$ ]] && (( CLIENT_COUNT >= 1 && CLIENT_COUNT <= 100 )) \
    || fail '账号数量必须是 1–100。'
CLIENT_PREFIX="$(ask '客户端备注前缀（例如 LA01）' 'VPS')"
CLIENT_PREFIX="$(printf '%s' "$CLIENT_PREFIX" | tr -cd 'A-Za-z0-9_-')"
[[ -n "$CLIENT_PREFIX" ]] || fail '备注前缀不能为空。'

python3 - "$STATE_FILE" "$CLIENT_COUNT" "$CLIENT_PREFIX" <<'PY'
import json,sys,uuid
path,count,prefix=sys.argv[1],int(sys.argv[2]),sys.argv[3]
state=json.load(open(path)); clients=state['clients']
while len(clients)<count:
    number=len(clients)+1
    clients.append({'id':str(uuid.uuid4()),'email':f'{prefix}-{number:02d}@vless.local','remark':f'{prefix}-{number:02d}'})
state['clients']=clients
with open(path,'w') as handle:
    json.dump(state,handle,indent=2)
    handle.write('\n')
PY
chmod 600 "$STATE_FILE"

# Merge the managed inbounds, block-cn outbound and China rules into the existing config.
CONFIG_TMP="$TMP_DIR/config.json"
python3 - "$XRAY_CONFIG" "$CONFIG_TMP" "$STATE_FILE" "$FAMILY" "$REALITY_TARGET" "$REALITY_SNI" "$TAG4" "$TAG6" "$REALITY_MIN_CLIENT_VERSION" <<'PY'
import copy,json,os,re,sys
source,destination,state_path,family,target,sni,tag4,tag6,default_min_client=sys.argv[1:]
if os.path.exists(source):
    try: config=json.load(open(source))
    except Exception as exc: raise SystemExit(f'现有 Xray 配置不是合法 JSON，拒绝覆盖：{exc}')
else:
    config={}
if not isinstance(config,dict): raise SystemExit('Xray 配置根节点必须是 JSON object')
config.setdefault('inbounds',[])
if not isinstance(config['inbounds'],list): raise SystemExit('现有 inbounds 不是数组，拒绝修改')
state=json.load(open(state_path))
clients=[{'id':c['id'],'flow':'xtls-rprx-vision','email':c['email']} for c in state['clients']]
managed_tags={tag4,tag6}
def parse_version(value):
    if not isinstance(value,str):
        raise SystemExit(f'REALITY minClientVer 必须是 x.y.z 字符串：{value!r}')
    match=re.fullmatch(r'\s*(\d+)\.(\d+)\.(\d+)\s*',value)
    if not match:
        raise SystemExit(f'无法识别现有 REALITY minClientVer：{value!r}')
    return tuple(map(int,match.groups()))

# Use the current upstream REALITY floor, but never lower a stricter custom
# minClientVer already present in either managed inbound.
min_client_tuple=parse_version(default_min_client)
for inbound in config['inbounds']:
    if isinstance(inbound,dict) and inbound.get('tag') in managed_tags:
        if inbound.get('protocol')!='vless': raise SystemExit(f"tag {inbound.get('tag')} 已存在但不是 VLESS，拒绝覆盖")
        stream=inbound.get('streamSettings',{})
        if stream.get('security')!='reality':
            raise SystemExit(f"tag {inbound.get('tag')} 已存在但不是 REALITY，拒绝覆盖")
        old_min=stream.get('realitySettings',{}).get('minClientVer')
        if old_min not in (None,''):
            min_client_tuple=max(min_client_tuple,parse_version(old_min))
min_client_version='.'.join(map(str,min_client_tuple))

base={
    'port':443,
    'protocol':'vless',
    'settings':{'clients':clients,'decryption':'none'},
    'streamSettings':{
        'network':'raw',
        'security':'reality',
        'realitySettings':{
            'show':False,
            'target':target,
            'serverNames':[sni],
            'privateKey':state['privateKey'],
            'minClientVer':min_client_version,
            'shortIds':[state['shortId']]
        }
    }
}
for tag,listen,enabled in ((tag4,'0.0.0.0',family in ('1','3')),(tag6,'::',family in ('2','3'))):
    indexes=[i for i,item in enumerate(config['inbounds']) if isinstance(item,dict) and item.get('tag')==tag]
    if len(indexes)>1: raise SystemExit(f'发现重复的受管 inbound tag：{tag}，拒绝继续')
    if enabled or indexes:
        updated=copy.deepcopy(base); updated.update(tag=tag,listen=listen)
        if indexes: config['inbounds'][indexes[0]]=updated
        elif enabled: config['inbounds'].append(updated)

config.setdefault('outbounds',[])
if not isinstance(config['outbounds'],list): raise SystemExit('现有 outbounds 不是数组，拒绝修改')
if not config['outbounds']:
    config['outbounds'].append({'protocol':'freedom','tag':'direct'})
block=[item for item in config['outbounds'] if isinstance(item,dict) and item.get('tag')=='block-cn']
if len(block)>1: raise SystemExit('发现重复的 block-cn 出站标签，拒绝继续')
if block:
    if block[0].get('protocol')!='blackhole': raise SystemExit('block-cn 标签已被其他出站占用，拒绝覆盖')
else:
    config['outbounds'].append({'protocol':'blackhole','tag':'block-cn','settings':{}})

routing=config.setdefault('routing',{})
if not isinstance(routing,dict): raise SystemExit('现有 routing 不是 object，拒绝修改')
if routing.get('script'):
    raise SystemExit('现有 routing.script 会接管路由选择；为避免中国大陆拦截规则失效，拒绝自动合并。')
rules=routing.setdefault('rules',[])
if not isinstance(rules,list): raise SystemExit('现有 routing.rules 不是数组，拒绝修改')
strategy=routing.get('domainStrategy','AsIs')
if strategy not in (None,'','AsIs','IPIfNonMatch','IPOnDemand'):
    raise SystemExit(f'不支持当前 routing.domainStrategy：{strategy}')
# IPIfNonMatch can skip geoip matching when a later existing rule already
# matches the domain. IPOnDemand resolves the domain when the CN IP rule is
# reached, before unrelated downstream rules can select another outbound.
routing['domainStrategy']='IPOnDemand'
active_tags=[tag for tag in (tag4,tag6) if any(isinstance(item,dict) and item.get('tag')==tag for item in config['inbounds'])]
if not active_tags: raise SystemExit('没有找到本脚本管理的 VLESS 入站，拒绝添加中国大陆拦截规则')

def is_managed_cn_rule(rule):
    if not isinstance(rule,dict) or rule.get('type')!='field' or rule.get('outboundTag')!='block-cn':
        return False
    tags=rule.get('inboundTag',[])
    if not isinstance(tags,list) or not any(tag in active_tags for tag in tags):
        return False
    return rule.get('domain')==['geosite:cn'] or rule.get('ip')==['geoip:cn']
rules=[rule for rule in rules if not is_managed_cn_rule(rule)]
cn_domain_rule={'type':'field','inboundTag':active_tags,'domain':['geosite:cn'],'outboundTag':'block-cn'}
cn_ip_rule={'type':'field','inboundTag':active_tags,'ip':['geoip:cn'],'outboundTag':'block-cn'}
routing['rules']=[cn_domain_rule,cn_ip_rule]+rules
with open(destination,'w') as handle:
    json.dump(config,handle,ensure_ascii=False,indent=2)
    handle.write('\n')
PY

log '执行 Xray 配置测试...'
"$XRAY_BIN" run -test -config "$CONFIG_TMP" || fail 'Xray 配置测试失败；不会替换现有正式配置。'
XRAY_GROUP="$(getent group xray | cut -d: -f1)"
[[ -n "$XRAY_GROUP" ]] || fail '未找到 xray 用户组。'
install -d -o root -g "$XRAY_GROUP" -m 0750 "$(dirname "$XRAY_CONFIG")"
install -o root -g "$XRAY_GROUP" -m 0640 "$CONFIG_TMP" "${XRAY_CONFIG}.new"
mv -f "${XRAY_CONFIG}.new" "$XRAY_CONFIG"

# Dedicated iptables chains: do not flush INPUT, change default policies or touch UDP/443.
cat > "$FW_SCRIPT" <<'FW'
#!/usr/bin/env bash
set -euo pipefail
apply_family() {
    local bin="$1" chain='VLESS_REALITY_IN'
    command -v "$bin" >/dev/null 2>&1 || { [[ "$bin" == ip6tables ]] && return 0; echo "$bin not found" >&2; return 1; }
    "$bin" -S INPUT >/dev/null 2>&1 || { [[ "$bin" == ip6tables ]] && return 0; echo "$bin INPUT chain unavailable" >&2; return 1; }
    if ! "$bin" -S "$chain" >/dev/null 2>&1; then
        "$bin" -N "$chain"
    else
        "$bin" -S "$chain" | grep -Eq -- '--comment vless-reality-managed-chain-v[23]' || {
            echo "Refusing to flush unowned chain $chain in $bin" >&2
            return 1
        }
    fi
    "$bin" -F "$chain"
    "$bin" -A "$chain" -p tcp --dport 10085 -m comment --comment 'vless-reality-ssh-10085' -j ACCEPT
    "$bin" -A "$chain" -p tcp --dport 80 -m comment --comment 'vless-reality-http-acme-80' -j ACCEPT
    "$bin" -A "$chain" -p tcp --dport 443 -m comment --comment 'vless-reality-tcp-443' -j ACCEPT
    "$bin" -A "$chain" -m comment --comment 'vless-reality-managed-chain-v3' -j RETURN
    "$bin" -C INPUT -j "$chain" 2>/dev/null || "$bin" -I INPUT 1 -j "$chain"
    if [[ "$bin" == iptables ]]; then
        "$bin" -C INPUT -p icmp --icmp-type echo-request -m comment --comment 'vless-reality-drop-ping' -j DROP 2>/dev/null \
            || "$bin" -I INPUT 2 -p icmp --icmp-type echo-request -m comment --comment 'vless-reality-drop-ping' -j DROP
    else
        "$bin" -C INPUT -p ipv6-icmp --icmpv6-type echo-request -m comment --comment 'vless-reality-drop-ping6' -j DROP 2>/dev/null \
            || "$bin" -I INPUT 2 -p ipv6-icmp --icmpv6-type echo-request -m comment --comment 'vless-reality-drop-ping6' -j DROP
    fi
}
apply_family iptables
apply_family ip6tables
FW
chmod 700 "$FW_SCRIPT"
cat > "$FW_UNIT" <<EOF
[Unit]
Description=VLESS REALITY dedicated iptables rules
After=network-pre.target
Before=network.target
[Service]
Type=oneshot
ExecStart=${FW_SCRIPT}
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now vless-reality-firewall.service

# Weekly Xray update with binary/config/geodata backup, validation and rollback.
cat > "$UPDATE_SCRIPT" <<'UPD'
#!/usr/bin/env bash
set -Eeuo pipefail
XRAY_BIN=/usr/local/bin/xray
XRAY_CONFIG=/usr/local/etc/xray/config.json
XRAY_ASSET_DIR=/usr/local/share/xray
INSTALLER_URL=https://github.com/XTLS/Xray-install/raw/main/install-release.sh
STATE_DIR=/root/vless-reality
MIN_VERSION=26.9.8

exec 9>/run/lock/vless-reality-xray-update.lock
flock -n 9 || { echo 'Another Xray update is already running; skip.'; exit 0; }
BACKUP="$(mktemp -d "$STATE_DIR/backups/update-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
chmod 700 "$BACKUP"
[[ -x "$XRAY_BIN" ]] || { echo 'Xray binary not found.' >&2; exit 1; }
cp -a "$XRAY_BIN" "$BACKUP/xray.before"
[[ -f "$XRAY_CONFIG" ]] && cp -a "$XRAY_CONFIG" "$BACKUP/config.json.before"
mkdir -p "$XRAY_ASSET_DIR"
for file in geoip.dat geosite.dat; do
    [[ -s "$XRAY_ASSET_DIR/$file" ]] && cp -a "$XRAY_ASSET_DIR/$file" "$BACKUP/$file.before"
done
TMP="$(mktemp -d)"
ROLLBACK_DONE=0

version_line() {
    local output
    output="$("$XRAY_BIN" version 2>&1)"
    printf '%s' "${output%%$'\n'*}"
}
version_at_least() {
    python3 - "$1" "$2" <<'PYVER'
import re,sys
def parse(value):
    m=re.search(r'(\d+)\.(\d+)\.(\d+)',value)
    if not m: raise ValueError(value)
    return tuple(map(int,m.groups()))
try: current=parse(sys.argv[1]); required=parse(sys.argv[2])
except ValueError:
    print('Cannot parse Xray version: '+sys.argv[1],file=sys.stderr)
    raise SystemExit(2)
raise SystemExit(0 if current>=required else 1)
PYVER
}
restore_old() {
    [[ "$ROLLBACK_DONE" == 1 ]] && return 0
    echo 'Restoring previous Xray binary/config/geodata...' >&2
    cp -a "$BACKUP/xray.before" "$XRAY_BIN"
    if [[ -f "$BACKUP/config.json.before" ]]; then
        cp -a "$BACKUP/config.json.before" "$XRAY_CONFIG"
    fi
    for file in geoip.dat geosite.dat; do
        if [[ -s "$BACKUP/$file.before" ]]; then
            cp -a "$BACKUP/$file.before" "$XRAY_ASSET_DIR/$file"
        else
            rm -f "$XRAY_ASSET_DIR/$file"
        fi
    done
    ROLLBACK_DONE=1
    systemctl restart xray.service || true
}

finish_update() {
    local rc=$?
    trap - EXIT
    if [[ "$rc" -ne 0 && "$ROLLBACK_DONE" == 0 ]]; then
        echo 'Unexpected Xray update failure; rolling back.' >&2
        restore_old || true
    fi
    rm -rf "$TMP"
    exit "$rc"
}
trap finish_update EXIT

curl -fL --retry 3 --connect-timeout 10 "$INSTALLER_URL" -o "$TMP/install-release.sh"
chmod 700 "$TMP/install-release.sh"
if ! bash "$TMP/install-release.sh" install --no-update-service --manually-restart-later; then
    echo 'Xray installer failed; restoring previous binary/config/geodata.' >&2
    restore_old
    exit 1
fi
if ! bash "$TMP/install-release.sh" update-geodata; then
    echo 'Xray geodata update failed; restoring previous binary/config/geodata.' >&2
    restore_old
    exit 1
fi
CURRENT_VERSION="$(version_line)" || {
    echo 'Unable to read updated Xray version; restoring previous files.' >&2
    restore_old
    exit 1
}
if ! version_at_least "$CURRENT_VERSION" "$MIN_VERSION"; then
    echo "Updated Xray is older than $MIN_VERSION or version is unknown; restoring previous files." >&2
    restore_old
    exit 1
fi
if [[ ! -s "$XRAY_ASSET_DIR/geoip.dat" || ! -s "$XRAY_ASSET_DIR/geosite.dat" ]]; then
    echo 'Updated GeoIP/GeoSite data is missing; restoring previous files.' >&2
    restore_old
    exit 1
fi
if ! "$XRAY_BIN" run -test -config "$XRAY_CONFIG"; then
    echo 'Updated Xray failed config test; restoring previous binary/config/geodata.' >&2
    restore_old
    exit 1
fi
if ! systemctl restart xray.service || ! systemctl is-active --quiet xray.service; then
    echo 'Updated Xray failed to start; restoring previous binary/config/geodata.' >&2
    restore_old
    exit 1
fi
CURRENT_VERSION="$(version_line)" || {
    echo 'Unable to read final Xray version; restoring previous files.' >&2
    restore_old
    exit 1
}
printf 'Xray update completed: %s\n' "$CURRENT_VERSION"
# Prune only after a successful update; retain the latest eight update backups.
mapfile -t OLD_UPDATE_BACKUPS < <(
    find "$STATE_DIR/backups" -mindepth 1 -maxdepth 1 -type d -name 'update-*' \
        -printf '%T@ %p\n' | sort -nr | awk 'NR > 8 { sub(/^[^ ]+ /, ""); print }'
)
for old_backup in "${OLD_UPDATE_BACKUPS[@]}"; do
    [[ "$old_backup" == "$STATE_DIR/backups/"* ]] && rm -rf -- "$old_backup"
done
UPD
chmod 700 "$UPDATE_SCRIPT"
cat > "$UPDATE_SERVICE" <<EOF
[Unit]
Description=Weekly Xray-core update (VLESS REALITY)
[Service]
Type=oneshot
ExecStart=${UPDATE_SCRIPT}
EOF
cat > "$UPDATE_TIMER" <<'EOF'
[Unit]
Description=Weekly Xray-core update timer
[Timer]
OnCalendar=Sun *-*-* 04:20:00
RandomizedDelaySec=30m
Persistent=true
[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now vless-reality-xray-update.timer

# Start Xray only after the merged configuration has passed validation and been installed.
if ! systemctl restart xray.service || ! systemctl is-active --quiet xray.service; then
    fail 'Xray 启动失败；安装事务将恢复之前的 Xray 文件。请检查 journalctl -u xray。'
fi
XRAY_FINAL_VERSION="$(xray_version_line)" || fail '无法读取已启动的 Xray 版本。'
XRAY_TX_COMMITTED=1
# Prune only after the Xray transaction has committed successfully.
prune_backup_dirs 'install-*' 8

# Export share links and PNG/terminal QR codes. README.txt is not a client URI.
python3 - "$STATE_FILE" "$SHARE_DIR" "$REALITY_SNI" "$FAMILY" "${SERVER_IPV4:-}" "${SERVER_IPV6:-}" "$VLESS_PORT" <<'PY'
import json,os,re,sys,urllib.parse
state_path,out,sni,family,ip4,ip6,port=sys.argv[1:]
state=json.load(open(state_path)); os.makedirs(out,mode=0o700,exist_ok=True)
# Remove only files previously generated by this script, so an old IPv6/IPv4
# share file is not displayed after changing the selected address family.
for entry in os.scandir(out):
    if entry.is_file() and entry.name.endswith((
        '-IPv4.txt','-IPv6.txt','-IPv4.png','-IPv6.png'
    )):
        os.unlink(entry.path)
readme=[
    'VLESS + REALITY + Vision share bundle',
    'Client address: VPS public IP (not the domain)',
    f'SNI: {sni}',
    'Server target: 127.0.0.1:8443 (local Nginx TLS fallback)',
    f'Client count: {len(state["clients"])}',
    'Keep this directory private.'
]
for client in state['clients']:
    hosts=[]
    if family in ('1','3') and ip4: hosts.append(('IPv4',ip4))
    if family in ('2','3') and ip6: hosts.append(('IPv6',ip6))
    for label,host in hosts:
        formatted=f'[{host}]' if ':' in host else host
        query=urllib.parse.urlencode([
            ('encryption','none'),('flow','xtls-rprx-vision'),('security','reality'),
            ('sni',sni),('fp','chrome'),('pbk',state['publicKey']),
            ('sid',state['shortId']),('type','tcp')
        ])
        link=f'vless://{client["id"]}@{formatted}:{port}?{query}#{urllib.parse.quote(client["remark"]+"-"+label,safe="")}'
        safe_name=re.sub(r'[^A-Za-z0-9_.-]+','_',client['remark']).strip('._') or 'client'
        filename=f'{safe_name}-{label}'
        with open(os.path.join(out,filename+'.txt'),'w') as handle: handle.write(link+'\n')
        readme.append(f'{filename}: {link}')
with open(os.path.join(out,'README.txt'),'w') as handle: handle.write('\n'.join(readme)+'\n')
PY

find "$SHARE_DIR" -maxdepth 1 -type f -name '*.txt' ! -name 'README.txt' -print0 |
while IFS= read -r -d '' file; do
    link="$(cat "$file")"
    case "$link" in
        vless://*) ;;
        *) echo "[WARN] 跳过非 VLESS 分享文件：$file" >&2; continue ;;
    esac
    qrencode -o "${file%.txt}.png" -s 10 -m 4 -l M "$link"
    chmod 600 "$file" "${file%.txt}.png"
done
find "$SHARE_DIR" -maxdepth 1 -type f -exec chmod 600 {} +

echo
echo '============================================================'
echo ' VLESS + REALITY 客户端二维码'
echo '============================================================'
shopt -s nullglob
for file in "$SHARE_DIR"/*.txt; do
    [[ "$(basename "$file")" == 'README.txt' ]] && continue
    link="$(cat "$file")"
    [[ "$link" == vless://* ]] || continue
    echo
echo '------------------------------------------------------------'
    echo "客户端：$(basename "$file" .txt)"
    echo "连接地址：$(python3 - "$link" <<'PYHOST'
import sys,urllib.parse
print(urllib.parse.urlsplit(sys.argv[1]).hostname or '')
PYHOST
)"
    echo "REALITY SNI：${REALITY_SNI}"
    echo '分享链接：'
    echo "$link"
    echo
    echo '高对比度终端二维码（小火箭 / v2rayNG / XrayNG）：'
    if qrencode -t ASCII -m 4 -l M "$link" > "$TMP_DIR/qr-ascii.txt"; then
        if python3 - "$TMP_DIR/qr-ascii.txt" <<'PYQR'
from pathlib import Path
import shutil,sys

raw_rows=Path(sys.argv[1]).read_text(encoding='ascii').splitlines()
if not raw_rows or len({len(row) for row in raw_rows}) != 1 or len(raw_rows[0]) % 2:
    raise SystemExit('qrencode ASCII 输出尺寸异常')
if any(raw_rows[y][x:x+2] not in ('##','  ')
       for y in range(len(raw_rows)) for x in range(0,len(raw_rows[y]),2)):
    raise SystemExit('qrencode ASCII 输出包含无法识别的字符')

# Convert qrencode's two-character-wide ASCII modules to a boolean matrix.
matrix=[[row[x:x+2] == '##' for x in range(0,len(row),2)] for row in raw_rows]
module_width=len(matrix[0])
if len(matrix) % 2:
    matrix.append([False] * module_width)

# Two QR rows are packed into one terminal cell using Unicode upper-half block.
# This keeps each QR module close to square while using only one column/module.
required_columns=module_width
terminal_columns=shutil.get_terminal_size((100,40)).columns
if terminal_columns < required_columns:
    print(
        f'[WARN] 当前 SSH 终端宽度 {terminal_columns} 列，'
        f'二维码需要 {required_columns} 列；请扩大窗口后重新运行，或扫描 PNG。',
        file=sys.stderr
    )
    raise SystemExit(2)

for y in range(0,len(matrix),2):
    output=[]
    last_style=None
    for x in range(module_width):
        top=matrix[y][x]
        bottom=matrix[y+1][x]
        if top and bottom:
            style='40'       # both modules black: black cell
            glyph=' '
        elif not top and not bottom:
            style='47'       # both modules white: white cell
            glyph=' '
        elif top and not bottom:
            style='30;47'    # black upper half, white lower half
            glyph='▀'
        else:
            style='37;40'    # white upper half, black lower half
            glyph='▀'
        if style != last_style:
            output.append(f'\033[{style}m')
            last_style=style
        output.append(glyph)
    sys.stdout.write(''.join(output)+'\033[0m\n')
PYQR
        then
            :
        else
            warn '终端宽度不足或二维码渲染失败；请扩大 SSH 窗口，或扫描对应 PNG 文件。'
        fi
    else
        warn 'ASCII 终端二维码生成失败；请扫描对应 PNG 文件。'
    fi
    echo "PNG 文件：${file%.txt}.png"
    echo
done
shopt -u nullglob

cat <<EOF
============================================================
 VLESS + REALITY + Vision 配置完成
============================================================
Xray：${XRAY_FINAL_VERSION}
服务：$(systemctl is-active xray.service)
客户端连接地址：VPS 公网 IP（分享链接仅生成 IP 地址）
REALITY SNI：${REALITY_SNI}
REALITY target：${REALITY_TARGET}
本机 TLS 网站：127.0.0.1:8443（Nginx）
证书：${CERT_DIR}/fullchain.pem
监听：TCP ${VLESS_PORT}
SSH 防火墙放行：TCP ${SSH_PORT}
客户端账号总数：$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["clients"]))' "$STATE_FILE")
配置：${XRAY_CONFIG}
密钥/账号状态：${STATE_FILE}
分享链接与二维码：${SHARE_DIR}
安装备份：${BACKUP_DIR}
自动更新：vless-reality-xray-update.timer（每周日 04:20，随机延迟）
防火墙：独立 iptables chain；只处理 TCP ${SSH_PORT}/80/${VLESS_PORT} 和 ICMP Echo Request。
证书自动续期：acme.sh 日常 cron + Nginx reload hook。
中国大陆目的地址拦截：本脚本 VLESS 入站的 geosite:cn + geoip:cn；domainStrategy=IPOnDemand。
Geo 数据：官方 GeoIP Full / GeoSite Expanded；安装时和每周更新时同步更新。
REALITY 客户端版本：显式设置 minClientVer=${REALITY_MIN_CLIENT_VERSION}；重跑时保留已有更高门槛，不会降低。

重要：需要云安全组放行 TCP 80、TCP ${SSH_PORT} 和 TCP ${VLESS_PORT}。
TCP 8443 仅监听本机回环地址；UDP 443 完全不处理。
Xray 默认出站为 VPS direct；若原配置有自定义 outbounds/routing，实际出站遵循原配置。
本规则只拦截通过本脚本 VLESS 入站访问的中国大陆目的地址，不是整台 VPS 的系统级回国封锁。
============================================================
EOF
