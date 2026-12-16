#!/usr/bin/env bash
set -Eeuo pipefail

# VLESS + REALITY + Vision installer for Debian/Ubuntu systemd VPS.
# This script manages only its tagged Xray inbounds and its own iptables chains.
XRAY_INSTALLER_URL="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
XRAY_BIN="/usr/local/bin/xray"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
XRAY_ASSET_DIR="/usr/local/share/xray"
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
FLOW="xtls-rprx-vision"
TAG4="vless-reality-v4-in"
TAG6="vless-reality-v6-in"
TMP_DIR=""

log(){ printf '\033[32m[INFO]\033[0m %s\n' "$*"; }
warn(){ printf '\033[33m[WARN]\033[0m %s\n' "$*"; }
err(){ printf '\033[31m[ERROR]\033[0m %s\n' "$*" >&2; }
fail(){ err "$*"; exit 1; }
cleanup(){ [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"; }
trap cleanup EXIT
ask(){ local p="$1" d="${2:-}" a; if [[ -n "$d" ]]; then read -r -p "$p [$d]: " a </dev/tty; printf '%s' "${a:-$d}"; else read -r -p "$p: " a </dev/tty; printf '%s' "$a"; fi; }
valid_domain(){ python3 - "$1" <<'PY'
import re,sys
s=sys.argv[1].strip().rstrip('.')
if not s or len(s)>253: raise SystemExit(1)
try: s=s.encode('idna').decode('ascii')
except Exception: raise SystemExit(1)
r=re.compile(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$')
if len(s.split('.'))<2 or any(not r.fullmatch(x) for x in s.split('.')): raise SystemExit(1)
PY
}
valid_ip(){ python3 - "$1" "$2" <<'PY'
import ipaddress,sys
try: a=ipaddress.ip_address(sys.argv[1])
except ValueError: raise SystemExit(1)
if a.version!=int(sys.argv[2]) or not a.is_global: raise SystemExit(1)
PY
}
xray_version_at_least(){
    local version_line="$1" required="$2"
    python3 - "$version_line" "$required" <<'PY'
import re,sys

def parse(s):
    m=re.search(r'(\d+)\.(\d+)\.(\d+)',s)
    if not m: raise SystemExit(2)
    return tuple(map(int,m.groups()))
try:
    raise SystemExit(0 if parse(sys.argv[1]) >= parse(sys.argv[2]) else 1)
except SystemExit as e:
    if e.code == 2:
        print('无法识别 Xray 版本：'+sys.argv[1],file=sys.stderr)
    raise
PY
}

[[ $EUID -eq 0 ]] || fail '请使用 root 运行。'
[[ -r /dev/tty && -w /dev/tty ]] || fail '需要交互式 SSH 终端。'
[[ -r /etc/os-release ]] || fail '无法识别系统。'
# shellcheck disable=SC1091
source /etc/os-release
case "${ID:-}" in debian|ubuntu) ;; *) fail '仅支持 Debian / Ubuntu。' ;; esac
command -v systemctl >/dev/null || fail '需要 systemd。'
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
使用 Let’s Encrypt HTTP-01 申请/续期证书；需要开放 TCP 80，不需要 Cloudflare API Token。
Nginx 的 ACME 验证站点监听 TCP 80；TLS 回落网站只监听 127.0.0.1:8443。
UDP ${VLESS_PORT} 完全不处理，不检查、不开放、不关闭、不修改。
仅管理本脚本自己的 Xray inbound tag 和 iptables chain。
不会配置 SOCKS5 住宅落地或上游代理；Xray 默认 direct 出站。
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

# Discover public addresses.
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
该域名只作为客户端连接地址，不是 REALITY 的目标站点。
EOF
CONNECT_DOMAIN="$(ask '输入本台 VPS 的 CF 二级域名/连接域名')"
CONNECT_DOMAIN="${CONNECT_DOMAIN,,}"; CONNECT_DOMAIN="${CONNECT_DOMAIN%.}"
valid_domain "$CONNECT_DOMAIN" || fail '连接域名格式不正确。'
CONNECT_DOMAIN="$(python3 - "$CONNECT_DOMAIN" <<'PY'
import sys
print(sys.argv[1].encode('idna').decode('ascii').lower())
PY
)"

cat <<'EOF'
连接域名同时用于 REALITY 的 SNI 和本机伪装网站证书。
客户端连接地址将使用 VPS 公网 IP，不使用域名；客户端 SNI 使用上面的 CF 二级域名。
REALITY 未通过认证的 TLS 请求会回落到本机 Nginx（127.0.0.1:8443）。
脚本使用 Let’s Encrypt HTTP-01 自动申请/续期证书：只需让域名 A/AAAA 解析到本机，并开放 TCP 80；不需要 Cloudflare API Token。
EOF
REALITY_SNI="$CONNECT_DOMAIN"
REALITY_TARGET="127.0.0.1:8443"

log '检查自有连接域名的 DNS 指向...'
python3 - "$CONNECT_DOMAIN" "$FAMILY" "${SERVER_IPV4:-}" "${SERVER_IPV6:-}" <<'PY'
import socket,sys
name,fam,ip4,ip6=sys.argv[1:]
def get(af):
    try: return sorted({x[4][0].split('%')[0] for x in socket.getaddrinfo(name,None,af,socket.SOCK_STREAM)})
    except OSError: return []
a=get(socket.AF_INET); aaaa=get(socket.AF_INET6)
print('A:',', '.join(a) if a else '无'); print('AAAA:',', '.join(aaaa) if aaaa else '无')
errors=[]
if fam in ('1','3') and ip4 not in a: errors.append('A 记录未包含当前 VPS IPv4')
if fam in ('2','3') and ip6 not in aaaa: errors.append('AAAA 记录未包含当前 VPS IPv6')
if fam=='1' and aaaa: errors.append('IPv4-only 模式检测到 AAAA，请删除错误 AAAA 或选择双栈')
if fam=='2' and a: errors.append('IPv6-only 模式检测到 A，请删除错误 A 或选择双栈')
if errors: print('；'.join(errors),file=sys.stderr); raise SystemExit(1)
PY

# Check only TCP/443. UDP/443 is intentionally not queried or modified.
TCP443_LISTENERS="$(ss -H -ltnp 2>/dev/null | awk '$4 ~ /:443$/')"
if [[ -n "$TCP443_LISTENERS" ]]; then
    printf '%s\n' "$TCP443_LISTENERS"
    if printf '%s\n' "$TCP443_LISTENERS" | grep -v 'users:(("xray"' | grep -q . || ! [[ -f "$XRAY_CONFIG" ]] || ! python3 - "$XRAY_CONFIG" "$TAG4" "$TAG6" <<'PYPORT'
import json,sys
try: c=json.load(open(sys.argv[1]))
except Exception: raise SystemExit(1)
raise SystemExit(0 if any(isinstance(x,dict) and x.get('tag') in sys.argv[2:] for x in c.get('inbounds',[])) else 1)
PYPORT
    then
        fail 'TCP 443 已被非本脚本管理的服务占用。为避免影响现有服务，停止安装；不会停止或覆盖占用端口的程序。'
    fi
    log 'TCP 443 由现有 Xray 管理入站监听，按增量更新模式继续。'
fi
if ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -Eq '(^|\]):10085$|:10085$'; then
    log '检测到 TCP 10085 正在监听。'
else
    warn '未检测到 TCP 10085 监听；脚本只放行防火墙，不会更改 SSH 配置。'
fi

# Install a private TLS fallback website, reachable only through loopback.
FALLBACK_LISTENERS="$(ss -H -ltnp 2>/dev/null | awk '$4 ~ /:8443$/')"
if [[ -n "$FALLBACK_LISTENERS" ]]; then
    if ! printf '%s\n' "$FALLBACK_LISTENERS" | grep -q 'users:(("nginx"' || [[ ! -f "$NGINX_CONF" ]] || ! grep -q 'Managed by vless-reality-auto-install' "$NGINX_CONF"; then
        printf '%s\n' "$FALLBACK_LISTENERS" >&2
        fail '本机 TCP 8443 已被其他服务占用；为避免影响现有服务，停止安装。'
    fi
fi
if [[ -e "$NGINX_CONF" ]] && ! grep -q 'Managed by vless-reality-auto-install' "$NGINX_CONF"; then
    fail "$NGINX_CONF 已存在且不是本脚本创建，拒绝覆盖。"
fi
if [[ -e "$ACME_HTTP_CONF" ]] && ! grep -q 'Managed by vless-reality-auto-install' "$ACME_HTTP_CONF"; then
    fail "$ACME_HTTP_CONF 已存在且不是本脚本创建，拒绝覆盖。"
fi
TCP80_LISTENERS="$(ss -H -ltnp 2>/dev/null | awk '$4 ~ /:80$/')"
if [[ -n "$TCP80_LISTENERS" ]] && printf '%s\n' "$TCP80_LISTENERS" | grep -v 'users:(("nginx"' | grep -q .; then
    printf '%s\n' "$TCP80_LISTENERS" >&2
    fail 'TCP 80 已被非 Nginx 服务占用。HTTP-01 证书验证需要 Nginx 使用 TCP 80；请先处理端口冲突。'
fi

if [[ "$NGINX_WAS_INSTALLED" == 0 ]]; then
    log '安装 Nginx（仅用于本机 TLS 回落网站）...'
    apt-get install -y nginx
    systemctl disable --now nginx.service >/dev/null 2>&1 || true
    rm -f /etc/nginx/sites-enabled/default
fi

ACME_BIN="$ACME_HOME/acme.sh"
ACME_EMAIL="$(ask 'Let’s Encrypt 通知邮箱（可留空）' '')"
if [[ ! -x "$ACME_BIN" ]]; then
    log '安装 acme.sh（使用 HTTP-01，不需要 Cloudflare API Token）...'
    curl -fL --retry 3 --connect-timeout 10 https://get.acme.sh -o "$TMP_DIR/acme-install.sh"
    if [[ -n "$ACME_EMAIL" ]]; then
        bash "$TMP_DIR/acme-install.sh" email="$ACME_EMAIL"
    else
        bash "$TMP_DIR/acme-install.sh"
    fi
fi
[[ -x "$ACME_BIN" ]] || fail 'acme.sh 安装失败。'

# HTTP-01 validation requires public TCP/80. Only ACME challenge paths are served.
HTTP_LISTEN_LINES=""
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
        ACME_RENEW_RC=$?
        [[ "$ACME_RENEW_RC" -eq 2 ]] || fail '证书续期失败；请检查 TCP 80、安全组及域名 A/AAAA 解析。'
    fi
else
    if [[ -f "$ACME_DOMAIN_CONF" ]]; then
        warn '发现该域名已有其他或未完成的 ACME 配置；本次将使用 HTTP-01 webroot 重新签发，采用 ECDSA P-384。'
        "$ACME_BIN" --issue --force --server letsencrypt --webroot "$NGINX_ROOT" -d "$CONNECT_DOMAIN" --keylength ec-384 || fail '切换到 HTTP-01 签发证书失败；请检查 TCP 80、安全组及域名解析。'
    else
        log '通过 HTTP-01 webroot 签发 ECDSA P-384 证书（不需要 Cloudflare API Token）...'
        "$ACME_BIN" --issue --server letsencrypt --webroot "$NGINX_ROOT" -d "$CONNECT_DOMAIN" --keylength ec-384 || fail '证书签发失败；请检查 TCP 80、安全组及域名 A/AAAA 解析。'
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
    --fullchain-file "$CERT_DIR/fullchain.pem" || fail '证书部署到 Nginx 目录失败。'
chmod 600 "$CERT_DIR/privkey.pem"
chmod 644 "$CERT_DIR/fullchain.pem"

# Create a simple default page only once; preserve customized page content on reruns.
if [[ ! -e "$NGINX_ROOT/index.html" ]]; then
    cat > "$NGINX_ROOT/index.html" <<HTML
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Welcome</title>
<style>body{font:16px/1.6 system-ui,sans-serif;margin:10vh auto;max-width:720px;padding:0 24px;color:#202124}h1{font-weight:500}p{color:#5f6368}</style></head>
<body><h1>Welcome</h1><p>The requested site is available.</p></body></html>
HTML
    chmod 644 "$NGINX_ROOT/index.html"
else
    log '保留现有回落网站首页，不覆盖你可能已经自定义的网页内容。'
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
    --reloadcmd 'systemctl reload nginx.service' || fail '设置证书自动部署/续期 reload hook 失败。'
chmod 600 "$CERT_DIR/privkey.pem"
chmod 644 "$CERT_DIR/fullchain.pem"
curl -fsS --connect-timeout 5 --max-time 10 --resolve "${CONNECT_DOMAIN}:8443:127.0.0.1" \
    "https://${CONNECT_DOMAIN}:8443/" -o /dev/null || fail '本机 TLS 回落网站自检失败（证书/SNI/监听端口）。'
log "本机 TLS 回落网站正常：127.0.0.1:8443；证书域名：$CONNECT_DOMAIN"

# Install/upgrade Xray without disabling Geo data. Preserve the existing config.
if [[ -f "$XRAY_CONFIG" ]]; then
    cp -a "$XRAY_CONFIG" "$BACKUP_ROOT/config-pre-install-$(date +%Y%m%d-%H%M%S).json"
fi
curl -fL --retry 3 --connect-timeout 10 "$XRAY_INSTALLER_URL" -o "$TMP_DIR/install-release.sh"
chmod 700 "$TMP_DIR/install-release.sh"
if [[ ! -x "$XRAY_BIN" ]] || ! systemctl cat xray.service >/dev/null 2>&1; then
    log '安装 / 补齐 Xray-core 与 systemd 服务...'
    bash "$TMP_DIR/install-release.sh" install --no-update-service --manually-restart-later
fi
[[ -x "$XRAY_BIN" ]] || fail 'Xray 安装后未找到 /usr/local/bin/xray。'

XRAY_VERSION_LINE="$("$XRAY_BIN" version | sed -n '1p')"
if ! xray_version_at_least "$XRAY_VERSION_LINE" '26.9.8'; then
    log '当前 Xray 低于 26.9.8，升级到当前正式版以保留新版 REALITY 握手要求...'
    bash "$TMP_DIR/install-release.sh" install --no-update-service --manually-restart-later
    XRAY_VERSION_LINE="$("$XRAY_BIN" version | sed -n '1p')"
fi
xray_version_at_least "$XRAY_VERSION_LINE" '26.9.8' || fail 'Xray 版本低于 26.9.8 或无法识别；拒绝生成可能放宽 REALITY 握手要求的配置。'
log "Xray：$XRAY_VERSION_LINE"

# Back up the current Geo data, update it, then verify both required files.
GEODATA_BACKUP_DIR="$(mktemp -d "$BACKUP_ROOT/geodata-pre-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
chmod 700 "$GEODATA_BACKUP_DIR"
mkdir -p "$XRAY_ASSET_DIR"
for data_file in geoip.dat geosite.dat; do
    [[ -s "$XRAY_ASSET_DIR/$data_file" ]] && cp -a "$XRAY_ASSET_DIR/$data_file" "$GEODATA_BACKUP_DIR/$data_file"
done
log '更新 Xray GeoIP / GeoSite 数据...'
if ! bash "$TMP_DIR/install-release.sh" update-geodata; then
    for data_file in geoip.dat geosite.dat; do
        if [[ -s "$GEODATA_BACKUP_DIR/$data_file" ]]; then
            cp -a "$GEODATA_BACKUP_DIR/$data_file" "$XRAY_ASSET_DIR/$data_file"
        fi
    done
    fail 'Xray 地理数据库更新失败；已恢复原有数据库（如有）。'
fi
[[ -s "$XRAY_ASSET_DIR/geoip.dat" ]] || fail '缺少 geoip.dat，无法启用中国大陆 IP 拦截。'
[[ -s "$XRAY_ASSET_DIR/geosite.dat" ]] || fail '缺少 geosite.dat，无法启用中国大陆域名拦截。'
chmod 644 "$XRAY_ASSET_DIR/geoip.dat" "$XRAY_ASSET_DIR/geosite.dat"
log 'GeoIP / GeoSite 数据库检查通过。'

# Load or create persistent identity. Existing UUIDs and keys are retained across reruns.
if [[ -s "$STATE_FILE" ]]; then
    log '读取已有密钥与客户端 UUID；不会重新生成或丢弃已有账号。'
    python3 - "$STATE_FILE" <<'PY'
import json,sys
x=json.load(open(sys.argv[1]))
for k in ('privateKey','publicKey','shortId','clients'):
    if k not in x: raise SystemExit('state.json 缺少字段：'+k)
if not isinstance(x['clients'],list): raise SystemExit('state.json clients 格式错误')
PY
else
    if [[ -f "$XRAY_CONFIG" ]] && python3 - "$XRAY_CONFIG" "$TAG4" "$TAG6" <<'PYCHK'
import json,sys
try: c=json.load(open(sys.argv[1]))
except Exception: raise SystemExit(1)
raise SystemExit(0 if any(isinstance(x,dict) and x.get('tag') in sys.argv[2:] for x in c.get('inbounds',[])) else 1)
PYCHK
    then
        fail '发现已有同名 VLESS/REALITY 入站，但缺少本脚本的 state.json。为避免覆盖旧 UUID/密钥，请先备份并迁移旧凭据，再运行新版。'
    fi
    log '首次生成 REALITY X25519 密钥与 shortId...'
    "$XRAY_BIN" x25519 > "$TMP_DIR/x25519.txt" 2>&1 || { cat "$TMP_DIR/x25519.txt" >&2; fail 'xray x25519 执行失败。'; }
    python3 - "$TMP_DIR/x25519.txt" "$STATE_FILE" <<'PY'
import json,re,secrets,sys
text=open(sys.argv[1],encoding='utf-8',errors='replace').read(); vals={}; labels=[]
for line in text.splitlines():
    if ':' not in line: continue
    label,value=line.split(':',1)
    label=re.sub(r'[^a-z]','',label.strip().lower())
    value=value.strip()
    if not value: continue
    labels.append(label)
    if label in ('privatekey','private'):
        vals['privateKey']=value
    elif label in ('password','passwordpublickey','publickey','public') or label.startswith('password'):
        vals['publicKey']=value
if not vals.get('privateKey') or not vals.get('publicKey'):
    found=', '.join(labels) if labels else '无可识别字段'
    raise SystemExit(f'无法解析 xray x25519 密钥输出；识别到的字段：{found}。请保留此信息以便排查，不要粘贴密钥内容。')
vals.update(shortId=secrets.token_hex(8),clients=[])
with open(sys.argv[2],'w') as f: json.dump(vals,f,indent=2); f.write('\n')
PY
    chmod 600 "$STATE_FILE"
fi

# Reconcile existing clients from managed inbounds; never silently discard credentials.
if [[ -f "$XRAY_CONFIG" ]]; then
python3 - "$XRAY_CONFIG" "$STATE_FILE" "$TAG4" "$TAG6" <<'PYRECON'
import json,sys
config_path,state_path,*tags=sys.argv[1:]
try: cfg=json.load(open(config_path))
except Exception: raise SystemExit(0)
state=json.load(open(state_path)); ids={c.get('id') for c in state['clients']}
for inbound in cfg.get('inbounds',[]):
    if not isinstance(inbound,dict) or inbound.get('tag') not in tags: continue
    reality=inbound.get('streamSettings',{}).get('realitySettings',{})
    if reality.get('privateKey') and reality['privateKey']!=state['privateKey']:
        raise SystemExit('现有受管入站的 REALITY privateKey 与 state.json 不一致；为避免更换节点身份，停止操作。')
    if reality.get('shortIds') and state['shortId'] not in reality['shortIds']:
        raise SystemExit('现有受管入站的 shortIds 与 state.json 不一致；为避免更换节点身份，停止操作。')
    for client in inbound.get('settings',{}).get('clients',[]):
        uid=client.get('id')
        if uid and uid not in ids:
            number=len(state['clients'])+1
            state['clients'].append({'id':uid,'email':client.get('email',f'imported-{number}@vless.local'),'remark':client.get('email',f'Imported-{number}')})
            ids.add(uid)
with open(state_path,'w') as f: json.dump(state,f,indent=2); f.write('\n')
PYRECON
fi

CLIENT_COUNT="$(ask '当前 VPS 需要的客户端 UUID 总数（1–100；已有账号会保留）' '1')"
[[ "$CLIENT_COUNT" =~ ^[0-9]+$ ]] && (( CLIENT_COUNT>=1 && CLIENT_COUNT<=100 )) || fail '账号数量必须是 1–100。'
CLIENT_PREFIX="$(ask '客户端备注前缀（例如 LA01）' 'VPS')"
CLIENT_PREFIX="$(printf '%s' "$CLIENT_PREFIX" | tr -cd 'A-Za-z0-9_-')"
[[ -n "$CLIENT_PREFIX" ]] || fail '备注前缀不能为空。'

# Extend state with new UUIDs only; never silently delete old clients.
python3 - "$STATE_FILE" "$CLIENT_COUNT" "$CLIENT_PREFIX" <<'PY'
import json,sys,uuid
p,n,prefix=sys.argv[1],int(sys.argv[2]),sys.argv[3]
x=json.load(open(p)); clients=x['clients']
while len(clients)<n:
    i=len(clients)+1; clients.append({'id':str(uuid.uuid4()),'email':f'{prefix}-{i:02d}@vless.local','remark':f'{prefix}-{i:02d}'})
x['clients']=clients
with open(p,'w') as f: json.dump(x,f,indent=2); f.write('\n')
PY
chmod 600 "$STATE_FILE"

# Build a merged Xray config: preserve unrelated top-level keys, inbounds and routing rules.
CONFIG_TMP="$TMP_DIR/config.json"
python3 - "$XRAY_CONFIG" "$CONFIG_TMP" "$STATE_FILE" "$FAMILY" "$REALITY_TARGET" "$REALITY_SNI" "$TAG4" "$TAG6" <<'PY'
import copy,json,os,sys
src,out,state_path,family,target,sni,tag4,tag6=sys.argv[1:]
if os.path.exists(src):
    try: cfg=json.load(open(src))
    except Exception as e: raise SystemExit(f'现有 Xray 配置不是合法 JSON，拒绝覆盖：{e}')
else:
    cfg={}
if not isinstance(cfg,dict): raise SystemExit('Xray 配置根节点必须是 JSON object')
if 'inbounds' not in cfg: cfg['inbounds']=[]
if not isinstance(cfg['inbounds'],list): raise SystemExit('现有 inbounds 不是数组，拒绝修改')
state=json.load(open(state_path))
clients=[{'id':c['id'],'flow':'xtls-rprx-vision','email':c['email']} for c in state['clients']]
managed={tag4,tag6}
for item in cfg['inbounds']:
    if isinstance(item,dict) and item.get('tag') in managed:
        if item.get('protocol')!='vless': raise SystemExit(f"tag {item.get('tag')} 已存在但不是 VLESS，拒绝覆盖")
        ss=item.get('streamSettings',{})
        if ss.get('security')!='reality': raise SystemExit(f"tag {item.get('tag')} 已存在但不是 REALITY，拒绝覆盖")

# Do not set minClientVer to an artificially low compatibility value.
# Current Xray REALITY handshake checks, including X25519MLKEM768 support, remain enabled.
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
            'shortIds':[state['shortId']]
        }
    }
}
for tag,listen,enabled in ((tag4,'0.0.0.0',family in ('1','3')),(tag6,'::',family in ('2','3'))):
    found=[i for i,x in enumerate(cfg['inbounds']) if isinstance(x,dict) and x.get('tag')==tag]
    if len(found)>1: raise SystemExit(f'发现重复的受管 inbound tag：{tag}，拒绝继续')
    if enabled or found:
        item=copy.deepcopy(base); item.update(tag=tag,listen=listen)
        if found: cfg['inbounds'][found[0]]=item
        elif enabled: cfg['inbounds'].append(item)

if not cfg.get('outbounds'):
    cfg['outbounds']=[{'protocol':'freedom','tag':'direct'}]
if not isinstance(cfg['outbounds'],list): raise SystemExit('现有 outbounds 不是数组，拒绝修改')
block_items=[x for x in cfg['outbounds'] if isinstance(x,dict) and x.get('tag')=='block-cn']
if len(block_items)>1: raise SystemExit('发现重复的 block-cn 出站标签，拒绝继续')
if block_items:
    if block_items[0].get('protocol')!='blackhole': raise SystemExit('block-cn 标签已被其他出站占用，拒绝覆盖')
else:
    cfg['outbounds'].append({'protocol':'blackhole','tag':'block-cn','settings':{}})

routing=cfg.setdefault('routing',{})
if not isinstance(routing,dict): raise SystemExit('现有 routing 不是 object，拒绝修改')
rules=routing.setdefault('rules',[])
if not isinstance(rules,list): raise SystemExit('现有 routing.rules 不是数组，拒绝修改')
strategy=routing.get('domainStrategy','AsIs')
if strategy in (None,'','AsIs'):
    routing['domainStrategy']='IPIfNonMatch'
elif strategy not in ('IPIfNonMatch','IPOnDemand'):
    raise SystemExit(f'不支持当前 routing.domainStrategy：{strategy}')
route_inbound_tags=[tag for tag in (tag4,tag6) if any(isinstance(x,dict) and x.get('tag')==tag for x in cfg['inbounds'])]
if not route_inbound_tags: raise SystemExit('没有找到本脚本管理的 VLESS 入站，拒绝添加拦截规则')

# Replace only the two exact rules managed by this script; keep all unrelated rules.
def is_our_cn_rule(rule):
    if not isinstance(rule,dict) or rule.get('type')!='field' or rule.get('outboundTag')!='block-cn':
        return False
    tags=rule.get('inboundTag', [])
    if not isinstance(tags,list) or not any(tag in route_inbound_tags for tag in tags):
        return False
    return rule.get('domain')==['geosite:cn'] or rule.get('ip')==['geoip:cn']
rules=[r for r in rules if not is_our_cn_rule(r)]
cn_domain_rule={
    'type':'field',
    'inboundTag':route_inbound_tags,
    'domain':['geosite:cn'],
    'outboundTag':'block-cn'
}
cn_ip_rule={
    'type':'field',
    'inboundTag':route_inbound_tags,
    'ip':['geoip:cn'],
    'outboundTag':'block-cn'
}
routing['rules']=[cn_domain_rule,cn_ip_rule]+rules
with open(out,'w') as f: json.dump(cfg,f,ensure_ascii=False,indent=2); f.write('\n')
PY

BACKUP_DIR="$(mktemp -d "$BACKUP_ROOT/install-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
chmod 700 "$BACKUP_DIR"
if [[ -f "$XRAY_CONFIG" ]]; then cp -a "$XRAY_CONFIG" "$BACKUP_DIR/config.json.before"; fi
log '执行 Xray 配置测试...'
"$XRAY_BIN" run -test -config "$CONFIG_TMP" || fail 'Xray 配置测试失败；现有配置未替换。'
install -d -o root -g "$(id -gn xray 2>/dev/null || echo root)" -m 0750 "$(dirname "$XRAY_CONFIG")"
install -o root -g "$(id -gn xray 2>/dev/null || echo root)" -m 0640 "$CONFIG_TMP" "${XRAY_CONFIG}.new"
mv -f "${XRAY_CONFIG}.new" "$XRAY_CONFIG"

# Dedicated iptables chains: do not flush INPUT, change default policies or touch UDP/443.
cat > "$FW_SCRIPT" <<'FW'
#!/usr/bin/env bash
set -euo pipefail
apply_family(){
    local bin="$1" chain="VLESS_REALITY_IN"
    command -v "$bin" >/dev/null 2>&1 || { [[ "$bin" == ip6tables ]] && return 0; echo "$bin not found" >&2; return 1; }
    "$bin" -S INPUT >/dev/null 2>&1 || { [[ "$bin" == ip6tables ]] && return 0; echo "$bin INPUT chain unavailable" >&2; return 1; }
    if ! "$bin" -S "$chain" >/dev/null 2>&1; then
        "$bin" -N "$chain"
    else
        "$bin" -S "$chain" | grep -q -- '--comment vless-reality-managed-chain-v2' || { echo "Refusing to flush unowned chain $chain in $bin" >&2; return 1; }
    fi
    "$bin" -F "$chain"
    "$bin" -A "$chain" -p tcp --dport 10085 -m comment --comment 'vless-reality-ssh-10085' -j ACCEPT
    "$bin" -A "$chain" -p tcp --dport 80 -m comment --comment 'vless-reality-http-acme-80' -j ACCEPT
    "$bin" -A "$chain" -p tcp --dport 443 -m comment --comment 'vless-reality-tcp-443' -j ACCEPT
    "$bin" -A "$chain" -m comment --comment 'vless-reality-managed-chain-v2' -j RETURN
    "$bin" -C INPUT -j "$chain" 2>/dev/null || "$bin" -I INPUT 1 -j "$chain"
    if [[ "$bin" == iptables ]]; then
        "$bin" -C INPUT -p icmp --icmp-type echo-request -m comment --comment 'vless-reality-drop-ping' -j DROP 2>/dev/null || "$bin" -I INPUT 2 -p icmp --icmp-type echo-request -m comment --comment 'vless-reality-drop-ping' -j DROP
    else
        "$bin" -C INPUT -p ipv6-icmp --icmpv6-type echo-request -m comment --comment 'vless-reality-drop-ping6' -j DROP 2>/dev/null || "$bin" -I INPUT 2 -p ipv6-icmp --icmpv6-type echo-request -m comment --comment 'vless-reality-drop-ping6' -j DROP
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

# Weekly Xray update: back up binary/config/geodata, update, test, restart or roll back.
cat > "$UPDATE_SCRIPT" <<'UPD'
#!/usr/bin/env bash
set -Eeuo pipefail
XRAY_BIN=/usr/local/bin/xray
XRAY_CONFIG=/usr/local/etc/xray/config.json
XRAY_ASSET_DIR=/usr/local/share/xray
INSTALLER_URL=https://github.com/XTLS/Xray-install/raw/main/install-release.sh
STATE_DIR=/root/vless-reality
exec 9>/run/lock/vless-reality-xray-update.lock
flock -n 9 || { echo "Another Xray update is already running; skip."; exit 0; }
BACKUP="$(mktemp -d "$STATE_DIR/backups/update-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
chmod 700 "$BACKUP"
[[ -x "$XRAY_BIN" ]] || { echo "Xray binary not found." >&2; exit 1; }
cp -a "$XRAY_BIN" "$BACKUP/xray.before"
[[ -f "$XRAY_CONFIG" ]] && cp -a "$XRAY_CONFIG" "$BACKUP/config.json.before"
mkdir -p "$XRAY_ASSET_DIR"
for f in geoip.dat geosite.dat; do
    [[ -s "$XRAY_ASSET_DIR/$f" ]] && cp -a "$XRAY_ASSET_DIR/$f" "$BACKUP/$f.before"
done
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
restore_old() {
    cp -a "$BACKUP/xray.before" "$XRAY_BIN"
    [[ -f "$BACKUP/config.json.before" ]] && cp -a "$BACKUP/config.json.before" "$XRAY_CONFIG"
    for f in geoip.dat geosite.dat; do
        if [[ -s "$BACKUP/$f.before" ]]; then
            cp -a "$BACKUP/$f.before" "$XRAY_ASSET_DIR/$f"
        else
            rm -f "$XRAY_ASSET_DIR/$f"
        fi
    done
    systemctl restart xray || true
}
version_at_least() {
    python3 - "$1" '26.9.8' <<'PYVER'
import re,sys
def parse(s):
    m=re.search(r'(\d+)\.(\d+)\.(\d+)',s)
    if not m: raise SystemExit(2)
    return tuple(map(int,m.groups()))
try:
    raise SystemExit(0 if parse(sys.argv[1]) >= parse(sys.argv[2]) else 1)
except SystemExit as e:
    if e.code == 2: print('Cannot parse Xray version: '+sys.argv[1],file=sys.stderr)
    raise
PYVER
}
curl -fL --retry 3 --connect-timeout 10 "$INSTALLER_URL" -o "$TMP/install-release.sh"
chmod 700 "$TMP/install-release.sh"
if ! bash "$TMP/install-release.sh" install --no-update-service --manually-restart-later; then
    echo "Xray installer failed; restoring previous binary/config/geodata." >&2
    restore_old
    exit 1
fi
if ! bash "$TMP/install-release.sh" update-geodata; then
    echo "Xray geodata update failed; restoring previous binary/config/geodata." >&2
    restore_old
    exit 1
fi
if ! version_at_least "$("$XRAY_BIN" version | sed -n '1p')"; then
    echo "Updated Xray is older than 26.9.8 or version is unknown; restoring previous files." >&2
    restore_old
    exit 1
fi
if [[ ! -s "$XRAY_ASSET_DIR/geoip.dat" || ! -s "$XRAY_ASSET_DIR/geosite.dat" ]]; then
    echo "Updated GeoIP/GeoSite data is missing; restoring previous files." >&2
    restore_old
    exit 1
fi
if ! "$XRAY_BIN" run -test -config "$XRAY_CONFIG"; then
    echo "Updated Xray failed config test; restoring previous binary/config/geodata." >&2
    restore_old
    exit 1
fi
if ! systemctl restart xray || ! systemctl is-active --quiet xray; then
    echo "Updated Xray failed to start; restoring previous binary/config/geodata." >&2
    restore_old
    exit 1
fi
printf 'Xray update completed: %s\n' "$("$XRAY_BIN" version | sed -n '1p')"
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

# Restart Xray and roll back the config if service startup fails.
if ! systemctl restart xray; then
    err 'Xray 启动失败，尝试恢复配置备份。'
    if [[ -f "$BACKUP_DIR/config.json.before" ]]; then
        cp -a "$BACKUP_DIR/config.json.before" "$XRAY_CONFIG"
        systemctl restart xray || true
    fi
    fail 'Xray 启动失败；请检查 journalctl -u xray。'
fi
systemctl is-active --quiet xray || fail 'Xray 服务未处于 active 状态。'

# Export links and QR codes. The client address is the VPS public IP; SNI is your domain.
python3 - "$STATE_FILE" "$SHARE_DIR" "$REALITY_SNI" "$FAMILY" "${SERVER_IPV4:-}" "${SERVER_IPV6:-}" "$VLESS_PORT" <<'PY'
import json,os,re,sys,urllib.parse
state_path,out,sni,fam,ip4,ip6,port=sys.argv[1:]
x=json.load(open(state_path)); os.makedirs(out,mode=0o700,exist_ok=True)
readme=[
    'VLESS + REALITY + Vision share bundle',
    'Client address: VPS public IP (not the domain)',
    f'SNI: {sni}',
    'Server target: 127.0.0.1:8443 (local Nginx TLS fallback)',
    f'Client count: {len(x["clients"])}',
    'Keep this directory private.'
]
for c in x['clients']:
    hosts=[]
    if fam in ('1','3') and ip4: hosts.append(('IPv4',ip4))
    if fam in ('2','3') and ip6: hosts.append(('IPv6',ip6))
    for label,host in hosts:
        h=f'[{host}]' if ':' in host else host
        q=urllib.parse.urlencode([
            ('encryption','none'),('flow','xtls-rprx-vision'),
            ('security','reality'),('sni',sni),('fp','chrome'),
            ('pbk',x['publicKey']),('sid',x['shortId']),('type','tcp')
        ])
        link=f'vless://{c["id"]}@{h}:{port}?{q}#{urllib.parse.quote(c["remark"]+"-"+label,safe="")}'
        safe_name=re.sub(r'[^A-Za-z0-9_.-]+','_',c['remark']).strip('._') or 'client'
        name=f'{safe_name}-{label}'
        with open(os.path.join(out,name+'.txt'),'w') as f: f.write(link+'\n')
        readme.append(f'{name}: {link}')
with open(os.path.join(out,'README.txt'),'w') as f: f.write('\n'.join(readme)+'\n')
PY

# Generate PNG QR codes from client URI files only; README is deliberately excluded.
find "$SHARE_DIR" -maxdepth 1 -type f -name '*.txt' ! -name 'README.txt' -print0 |
while IFS= read -r -d '' f; do
    link="$(cat "$f")"
    case "$link" in
        vless://*) ;;
        *) echo "[WARN] 跳过非 VLESS 分享文件：$f" >&2; continue ;;
    esac
    qrencode -o "${f%.txt}.png" -s 4 -m 2 "$link"
    chmod 600 "$f" "${f%.txt}.png"
done
find "$SHARE_DIR" -maxdepth 1 -type f -exec chmod 600 {} +

# Display links and terminal QR codes for all client files (not README).
echo
echo '============================================================'
echo ' VLESS + REALITY 客户端二维码'
echo '============================================================'
shopt -s nullglob
for f in "$SHARE_DIR"/*.txt; do
    [[ "$(basename "$f")" == 'README.txt' ]] && continue
    link="$(cat "$f")"
    [[ "$link" == vless://* ]] || continue
    echo
echo '------------------------------------------------------------'
    echo "客户端：$(basename "$f" .txt)"
    echo "连接地址：$(python3 - "$link" <<'PYHOST'
import sys,urllib.parse
u=urllib.parse.urlsplit(sys.argv[1])
print(u.hostname or '')
PYHOST
)"
    echo "REALITY SNI：${REALITY_SNI}"
    echo '分享链接：'
    echo "$link"
    echo
    echo '二维码（小火箭 / v2rayNG / XrayNG 通用）：'
    qrencode -t ANSIUTF8 -m 1 "$link"
    echo
done
shopt -u nullglob

cat <<EOF

============================================================
 VLESS + REALITY + Vision 配置完成
============================================================
Xray：$($XRAY_BIN version | sed -n '1p')
服务：$(systemctl is-active xray)
客户端连接地址：VPS 公网 IP（分享链接仅生成 IP 地址）
REALITY SNI：${REALITY_SNI}
REALITY target：${REALITY_TARGET}
本机 TLS 网站：127.0.0.1:8443（Nginx）
证书：${CERT_DIR}/fullchain.pem
监听：TCP ${VLESS_PORT}
SSH 防火墙放行：TCP ${SSH_PORT}
客户端账号总数：$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["clients"]))' "$STATE_FILE")
配置：${XRAY_CONFIG}
密钥/账号状态：${STATE_FILE}
分享链接与二维码：${SHARE_DIR}
备份：${BACKUP_DIR}
自动更新：vless-reality-xray-update.timer（每周日 04:20，随机延迟）
防火墙：独立 iptables chain；只处理 TCP ${SSH_PORT}/80/${VLESS_PORT} 和 ICMP Echo Request。
证书自动续期：acme.sh 日常 cron + Nginx reload hook。
中国大陆目的地址拦截：VLESS 入站的 geosite:cn + geoip:cn，IPv4 / IPv6。
Geo 数据：安装时更新；每周 Xray 自动更新时同步更新并在失败时回滚。
REALITY 客户端兼容：不设置低版本 minClientVer；保留新版 Xray 的握手要求。

重要：脚本开放 TCP 80（仅用于 ACME HTTP-01 证书签发/续期，其他 HTTP 路径返回 404）、TCP 443 和 TCP ${SSH_PORT}；
TCP 8443 仅监听本机回环地址，UDP 443 完全不处理。
请同时在 VPS 云安全组放行 TCP 80、TCP ${SSH_PORT} 和 TCP ${VLESS_PORT}。
Xray 默认出站为 VPS direct，尚未配置住宅 SOCKS5 出口。
============================================================
EOF
