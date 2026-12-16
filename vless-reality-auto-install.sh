#!/usr/bin/env bash
set -Eeuo pipefail

# VLESS + Vision + REALITY (self-steal) installer for Debian/Ubuntu + systemd.
# REALITY target: this VPS's own Nginx TLS site at 127.0.0.1:8443.
# One managed IPv4 / IPv6 / dual-stack listener on TCP 443.
# Managed Xray routing: geosite:cn + geoip:cn -> block-cn.
# UDP/443 is intentionally not touched.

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

NGINX_ACME_CONF="/etc/nginx/conf.d/vless-reality-acme-http.conf"
NGINX_TLS_CONF="/etc/nginx/conf.d/vless-reality-fallback.conf"
NGINX_ROOT="/var/www/vless-reality"
NGINX_SSL_ROOT="/etc/nginx/ssl/vless-reality"
ACME_HOME="/root/.acme.sh"
ACME_BIN="${ACME_HOME}/acme.sh"

SSH_PORT="${SSH_PORT:-}"
VLESS_PORT=443
NGINX_TARGET="127.0.0.1:8443"
TAG4="vless-reality-v4-in"
TAG6="vless-reality-v6-in"
LEGACY_TAG="vless-in"

TMP_DIR=""
INSTALLER_FILE=""
BACKUP_DIR=""
XRAY_CONFIG_TMP=""
XRAY_CHANGED=0
XRAY_COMMITTED=0
XRAY_WAS_ACTIVE=0
SERVER_IPV4=""
SERVER_IPV6=""
CONNECT_DOMAIN=""
EMAIL=""
FAMILY=""

log()  { printf '\033[32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[31m[ERROR]\033[0m %s\n' "$*" >&2; }
fail() { err "$*"; exit 1; }

cleanup() {
    [[ -z "$TMP_DIR" ]] || rm -rf "$TMP_DIR"
}

on_exit() {
    local rc=$?
    trap - EXIT
    if [[ "$rc" -ne 0 && "$XRAY_CHANGED" -eq 1 && "$XRAY_COMMITTED" -eq 0 ]]; then
        restore_xray_state || true
    fi
    cleanup
    exit "$rc"
}
trap on_exit EXIT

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

normalise_ip() {
    python3 - "$1" "$2" <<'PYCODE'
import ipaddress, sys
try:
    ip = ipaddress.ip_address(sys.argv[1].strip())
except ValueError:
    raise SystemExit(1)
if ip.version != int(sys.argv[2]) or not ip.is_global:
    raise SystemExit(1)
print(ip.compressed)
PYCODE
}

valid_domain() {
    python3 - "$1" <<'PYCODE'
import re, sys
value = sys.argv[1].strip().rstrip('.')
if not value or len(value) > 253:
    raise SystemExit(1)
try:
    value = value.encode('idna').decode('ascii')
except Exception:
    raise SystemExit(1)
label = re.compile(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$')
if len(value.split('.')) < 2 or any(not label.fullmatch(x) for x in value.split('.')):
    raise SystemExit(1)
PYCODE
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

version_at_least() {
    python3 - "$1" "$2" <<'PYCODE'
import re, sys

def parse(value):
    m = re.search(r'(\d+)\.(\d+)\.(\d+)', value)
    if not m:
        raise ValueError(value)
    return tuple(map(int, m.groups()))
try:
    current, required = parse(sys.argv[1]), parse(sys.argv[2])
except ValueError:
    print('无法识别 Xray 版本：' + sys.argv[1], file=sys.stderr)
    raise SystemExit(2)
raise SystemExit(0 if current >= required else 1)
PYCODE
}

xray_version_line() {
    local output
    output="$("$XRAY_BIN" version 2>&1)" || return 1
    printf '%s' "${output%%$'\n'*}"
}

check_root_os() {
    [[ "$EUID" -eq 0 ]] || fail '请使用 root 运行。'
    [[ -r /etc/os-release ]] || fail '无法识别操作系统。'
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ "${ID:-}" == debian || "${ID:-}" == ubuntu || "${ID_LIKE:-}" == *debian* ]] \
        || fail '仅支持 Debian / Ubuntu 系列系统。'
    command -v systemctl >/dev/null 2>&1 || fail '系统未检测到 systemd。'
}

install_dependencies() {
    log '安装系统依赖（不会安装或配置 HY2 / SOCKS5）。'
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y curl ca-certificates openssl python3 iproute2 iptables nginx qrencode socat
    unset DEBIAN_FRONTEND
}

detect_public_ips() {
    SERVER_IPV4="$(curl -4fsS --connect-timeout 5 --max-time 10 https://api.ipify.org 2>/dev/null || true)"
    SERVER_IPV6="$(curl -6fsS --connect-timeout 5 --max-time 10 https://api64.ipify.org 2>/dev/null || true)"
    SERVER_IPV4="$(normalise_ip "$SERVER_IPV4" 4 2>/dev/null || true)"
    SERVER_IPV6="$(normalise_ip "$SERVER_IPV6" 6 2>/dev/null || true)"
    [[ -n "$SERVER_IPV4" || -n "$SERVER_IPV6" ]] || fail '未检测到 VPS 公网 IPv4 或 IPv6。'
    [[ -n "$SERVER_IPV4" ]] && log "检测到公网 IPv4：$SERVER_IPV4" || warn '未检测到公网 IPv4。'
    [[ -n "$SERVER_IPV6" ]] && log "检测到公网 IPv6：$SERVER_IPV6" || warn '未检测到公网 IPv6。'
}

detect_ssh_port() {
    local detected=""
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        detected="${SSH_CONNECTION##* }"
    fi
    if ! valid_port "${detected:-}" && command -v sshd >/dev/null 2>&1; then
        detected="$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2; exit}' || true)"
    fi
    detected="${detected:-22}"
    SSH_PORT="$(ask '确认当前 VPS 的 SSH TCP 端口（脚本不会修改 sshd）' "${SSH_PORT:-$detected}")"
    valid_port "$SSH_PORT" || fail 'SSH 端口必须是 1–65535。'
}

collect_inputs() {
    local default_family=3
    [[ -n "$SERVER_IPV4" && -z "$SERVER_IPV6" ]] && default_family=1
    [[ -z "$SERVER_IPV4" && -n "$SERVER_IPV6" ]] && default_family=2

    cat <<'EOF'

选择本次配置的监听地址族：
  1) IPv4
  2) IPv6
  3) IPv4 + IPv6 双栈

EOF
    FAMILY="$(ask '选择 1/2/3' "$default_family")"
    case "$FAMILY" in 1|2|3) ;; *) fail '只能选择 1、2 或 3。' ;; esac

    if [[ "$FAMILY" == 1 || "$FAMILY" == 3 ]]; then
        [[ -n "$SERVER_IPV4" ]] || fail '当前 VPS 没有检测到公网 IPv4。'
        SERVER_IPV4="$(ask '确认 VPS 公网 IPv4' "$SERVER_IPV4")"
        SERVER_IPV4="$(normalise_ip "$SERVER_IPV4" 4)" || fail 'IPv4 地址无效。'
    else
        SERVER_IPV4=""
    fi

    if [[ "$FAMILY" == 2 || "$FAMILY" == 3 ]]; then
        [[ -n "$SERVER_IPV6" ]] || fail '当前 VPS 没有检测到公网 IPv6。'
        SERVER_IPV6="$(ask '确认 VPS 公网 IPv6' "$SERVER_IPV6")"
        SERVER_IPV6="$(normalise_ip "$SERVER_IPV6" 6)" || fail 'IPv6 地址无效。'
    else
        SERVER_IPV6=""
    fi

    cat <<'EOF'

请输入你自己的 Cloudflare 二级域名，例如 node.example.com。
Cloudflare DNS 必须使用 DNS only（灰云），A/AAAA 指向本台 VPS。
这个域名同时用作 REALITY 的 SNI / serverNames，以及 Nginx TLS 证书域名。
REALITY target 固定为本机 Nginx：127.0.0.1:8443，不需要第三方伪装域名。

EOF
    CONNECT_DOMAIN="$(ask '输入自己的 CF 二级域名/SNI')"
    CONNECT_DOMAIN="${CONNECT_DOMAIN,,}"
    CONNECT_DOMAIN="${CONNECT_DOMAIN%.}"
    valid_domain "$CONNECT_DOMAIN" || fail '域名格式不正确。'
    CONNECT_DOMAIN="$(python3 - "$CONNECT_DOMAIN" <<'PYCODE'
import sys
print(sys.argv[1].encode('idna').decode('ascii').lower())
PYCODE
)"

    EMAIL="$(ask '证书到期通知邮箱（可留空）' '')"
    if [[ -n "$EMAIL" && ! "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
        fail '邮箱格式不正确。'
    fi
}

verify_dns() {
    log '检查域名 DNS 是否直接解析到本 VPS（灰云检查）。'
    python3 - "$CONNECT_DOMAIN" "$FAMILY" "${SERVER_IPV4:-}" "${SERVER_IPV6:-}" <<'PYCODE' || fail 'DNS 检查未通过。请确认 Cloudflare 为 DNS only（灰云），并且 A/AAAA 指向当前 VPS。'
import socket, sys
name, family, ip4, ip6 = sys.argv[1:]

def resolve(af):
    try:
        return sorted({item[4][0].split('%')[0] for item in socket.getaddrinfo(name, None, af, socket.SOCK_STREAM)})
    except OSError:
        return []

a = resolve(socket.AF_INET)
aaaa = resolve(socket.AF_INET6)
print('A    : ' + (', '.join(a) if a else '无'))
print('AAAA : ' + (', '.join(aaaa) if aaaa else '无'))
errors = []
if family in ('1', '3') and (ip4 not in a or set(a) != {ip4}):
    errors.append('A 记录必须只解析到当前 VPS IPv4（请移除其他 A 地址）')
if family in ('2', '3') and (ip6 not in aaaa or set(aaaa) != {ip6}):
    errors.append('AAAA 记录必须只解析到当前 VPS IPv6（请移除其他 AAAA 地址）')
if family == '1' and aaaa:
    errors.append('IPv4-only 模式检测到 AAAA 记录；请删除 AAAA 或改用双栈')
if family == '2' and a:
    errors.append('IPv6-only 模式检测到 A 记录；请删除 A 或改用双栈')
if errors:
    print('；'.join(errors), file=sys.stderr)
    raise SystemExit(1)
PYCODE
}

managed_tag_exists() {
    [[ -s "$XRAY_CONFIG" ]] || return 1
    python3 - "$XRAY_CONFIG" "$TAG4" "$TAG6" <<'PYCODE'
import json, sys
try:
    cfg = json.load(open(sys.argv[1], encoding='utf-8'))
except Exception:
    raise SystemExit(1)
raise SystemExit(0 if any(isinstance(x, dict) and x.get('tag') in sys.argv[2:] for x in cfg.get('inbounds', [])) else 1)
PYCODE
}

check_tcp_port() {
    local port="$1" allowed_process="$2" label="$3" listeners
    listeners="$(ss -H -ltnp 2>/dev/null | awk -v p=":${port}" '$4 ~ (p "$")' || true)"
    [[ -n "$listeners" ]] || return 0
    if [[ "$allowed_process" == "xray" ]]; then
        printf '%s\n' "$listeners" | grep -q 'xray' || {
            printf '%s\n' "$listeners" >&2
            fail "TCP ${port} 已被非 Xray 服务占用（${label}）；为避免覆盖现有服务，停止。"
        }
        managed_tag_exists || fail "TCP ${port} 虽由 Xray 监听，但没有发现本项目的入站 tag；为避免覆盖，停止。"
        if [[ "$port" == 443 ]]; then
            python3 - "$XRAY_CONFIG" "$TAG4" "$TAG6" <<'PYPORT' || fail 'Xray 的 TCP 443 还存在非本项目入站；为避免端口冲突，停止。'
import json, sys
cfg = json.load(open(sys.argv[1], encoding='utf-8'))
tags = set(sys.argv[2:])
for inbound in cfg.get('inbounds', []):
    if not isinstance(inbound, dict):
        continue
    try:
        port = int(inbound.get('port', -1))
    except (TypeError, ValueError):
        continue
    if port == 443 and inbound.get('tag') not in tags:
        raise SystemExit(1)
PYPORT
        fi
    elif [[ "$allowed_process" == "nginx" ]]; then
        printf '%s\n' "$listeners" | grep -q 'nginx' || {
            printf '%s\n' "$listeners" >&2
            fail "TCP ${port} 已被非 Nginx 服务占用（${label}）；为避免覆盖，停止。"
        }
    fi
}

check_ports() {
    check_tcp_port 80 nginx "Let's Encrypt HTTP-01"
    check_tcp_port 443 xray 'VLESS + REALITY'
    local listeners8443
    listeners8443="$(ss -H -ltnp 2>/dev/null | awk '$4 ~ /:8443$/')"
    if [[ -n "$listeners8443" ]]; then
        printf '%s\n' "$listeners8443" | grep -q 'nginx' \
            || { printf '%s\n' "$listeners8443" >&2; fail 'TCP 8443 已被非 Nginx 服务占用。'; }
        [[ -f "$NGINX_TLS_CONF" ]] || fail 'TCP 8443 已由 Nginx 监听，但不是本项目现有配置；为避免覆盖，停止。'
    fi
    if ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -q ":${SSH_PORT}$"; then
        log "检测到 TCP ${SSH_PORT} 正在监听。"
    else
        warn "未检测到 TCP ${SSH_PORT} 监听；脚本只在防火墙链中放行该端口，不会修改 sshd 配置。"
    fi
}

create_nginx_http_config() {
    local listen_block candidate
    case "$FAMILY" in
        1) listen_block=$'    listen 0.0.0.0:80;\n' ;;
        2) listen_block=$'    listen [::]:80 ipv6only=on;\n' ;;
        3) listen_block=$'    listen 0.0.0.0:80;\n    listen [::]:80 ipv6only=on;\n' ;;
        *) fail '内部错误：未选择有效的地址族。' ;;
    esac
    while IFS= read -r -d '' candidate; do
        [[ "$candidate" == "$NGINX_ACME_CONF" || "$candidate" == "$NGINX_TLS_CONF" ]] && continue
        if grep -Fq "$CONNECT_DOMAIN" "$candidate"; then
            fail "其他 Nginx 配置文件可能已经使用域名 ${CONNECT_DOMAIN}：${candidate}。请先检查冲突，脚本不会覆盖它。"
        fi
    done < <(find -L /etc/nginx -type f \( -name '*.conf' -o -path '*/sites-enabled/*' \) -print0 2>/dev/null)

    install -d -m 0755 "$NGINX_ROOT/.well-known/acme-challenge"
    cat > "$NGINX_ACME_CONF" <<EOF
# Managed by vless-reality-auto-install.sh. HTTP-01 only.
server {
${listen_block}    server_name ${CONNECT_DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root ${NGINX_ROOT};
        default_type text/plain;
        try_files \$uri =404;
    }

    location / {
        return 404;
    }
}
EOF
    nginx -t || fail 'Nginx HTTP-01 配置测试失败。请检查现有 Nginx 配置。'
    systemctl enable --now nginx.service
    systemctl reload nginx.service
}

issue_certificate() {
    log "为 ${CONNECT_DOMAIN} 检查/部署 Let's Encrypt ECDSA P-384 证书（HTTP-01）。"

    if [[ ! -x "$ACME_BIN" ]]; then
        if [[ -n "$EMAIL" ]]; then
            curl -fsSL --retry 3 https://get.acme.sh | sh -s "email=${EMAIL}"
        else
            curl -fsSL --retry 3 https://get.acme.sh | sh
        fi
    fi
    [[ -x "$ACME_BIN" ]] || fail 'acme.sh 安装失败。'

    "$ACME_BIN" --set-default-ca --server letsencrypt

    local acme_domain_dir="${ACME_HOME}/${CONNECT_DOMAIN}_ecc"
    local acme_cert="${acme_domain_dir}/fullchain.cer"
    local acme_key="${acme_domain_dir}/${CONNECT_DOMAIN}.key"

    if [[ -s "$acme_cert" && -s "$acme_key" ]]; then
        # A valid existing certificate does not need to be renewed during
        # installation. acme.sh's own scheduled job will renew it when due.
        # In particular, recent acme.sh versions may return exit code 2 when
        # --renew is skipped by the CA's ARI renewal window. That is a normal
        # skip, not an installation failure.
        if openssl x509 -in "$acme_cert" -noout -checkhost "$CONNECT_DOMAIN" >/dev/null 2>&1 \
            && openssl x509 -in "$acme_cert" -noout -checkend 0 >/dev/null 2>&1; then
            log '发现已有且仍有效的 ECDSA 证书；本次不强制续期，直接部署现有证书。'
        else
            warn '发现已有证书，但证书已过期或域名不匹配；尝试强制续期。'
            "$ACME_BIN" --renew -d "$CONNECT_DOMAIN" --ecc --force \
                || fail '已有证书续期失败。请检查 acme.sh 日志及域名 HTTP-01 验证。'
        fi
    else
        if [[ -e "$acme_domain_dir" ]]; then
            warn '发现不完整的 ECC 证书目录；将尝试按 acme.sh 注册信息重新申请。'
        fi
        log '没有找到可用的 ECDSA 证书，开始首次申请...'
        "$ACME_BIN" --issue \
            --server letsencrypt \
            --webroot "$NGINX_ROOT" \
            -d "$CONNECT_DOMAIN" \
            --keylength ec-384 \
            || fail "Let's Encrypt ECDSA P-384 证书申请失败。"
    fi

    [[ -s "$acme_cert" && -s "$acme_key" ]] \
        || fail 'acme.sh 没有生成预期的 ECDSA fullchain 或私钥文件。'

    openssl x509 -in "$acme_cert" -noout -checkhost "$CONNECT_DOMAIN" \
        || fail "acme.sh 证书不包含域名 ${CONNECT_DOMAIN}。"
    openssl x509 -in "$acme_cert" -noout -checkend 0 \
        || fail 'acme.sh 中的证书已经过期。'

    # Verify that the certificate and private key are a matching pair.
    local cert_pub key_pub
    cert_pub="$(openssl x509 -in "$acme_cert" -pubkey -noout \
        | openssl pkey -pubin -outform DER 2>/dev/null \
        | sha256sum | awk '{print $1}')"
    key_pub="$(openssl pkey -in "$acme_key" -pubout -outform DER 2>/dev/null \
        | sha256sum | awk '{print $1}')"
    [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]] \
        || fail '证书与私钥不匹配，拒绝部署。'

    install -d -m 0700 "$NGINX_SSL_ROOT"

    # Install/deploy the existing or newly issued certificate to Nginx.
    # acme.sh stores this deployment command for future automatic renewals.
    "$ACME_BIN" --install-cert --ecc -d "$CONNECT_DOMAIN" \
        --key-file "${NGINX_SSL_ROOT}/${CONNECT_DOMAIN}.key" \
        --fullchain-file "${NGINX_SSL_ROOT}/${CONNECT_DOMAIN}.fullchain.pem" \
        --reloadcmd 'systemctl reload nginx.service'

    local deployed_cert="${NGINX_SSL_ROOT}/${CONNECT_DOMAIN}.fullchain.pem"
    local deployed_key="${NGINX_SSL_ROOT}/${CONNECT_DOMAIN}.key"

    [[ -s "$deployed_key" && -s "$deployed_cert" ]] \
        || fail "Let's Encrypt 证书部署失败，证书或私钥文件缺失。"

    openssl x509 -in "$deployed_cert" -noout -checkhost "$CONNECT_DOMAIN" \
        || fail '部署到 Nginx 的证书域名不匹配。'
    openssl x509 -in "$deployed_cert" -noout -checkend 0 \
        || fail '部署到 Nginx 的证书已过期。'

    chmod 600 "$deployed_key"
    chmod 644 "$deployed_cert"

    log "Let's Encrypt ECDSA P-384 证书检查及部署成功。"
}
create_nginx_tls_config() {
    local cert="${NGINX_SSL_ROOT}/${CONNECT_DOMAIN}.fullchain.pem"
    local key="${NGINX_SSL_ROOT}/${CONNECT_DOMAIN}.key"
    cat > "$NGINX_TLS_CONF" <<EOF
# Managed by vless-reality-auto-install.sh. REALITY self-steal target.
# Reject TLS handshakes with an unexpected SNI on the loopback-only target.
server {
    listen 127.0.0.1:8443 ssl default_server;
    server_name _;
    ssl_reject_handshake on;
}

server {
    listen 127.0.0.1:8443 ssl;
    server_name ${CONNECT_DOMAIN};

    ssl_certificate ${cert};
    ssl_certificate_key ${key};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ecdh_curve secp384r1;
    ssl_session_cache shared:VlessRealityTLS:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    root ${NGINX_ROOT};
    index index.html;
    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
    if [[ ! -s "${NGINX_ROOT}/index.html" ]]; then
        cat > "${NGINX_ROOT}/index.html" <<'EOF'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Welcome</title></head>
<body><main><h1>Welcome</h1><p>The site is running normally.</p></main></body></html>
EOF
        chmod 644 "${NGINX_ROOT}/index.html"
    fi
    nginx -t || fail 'Nginx TLS 回落站点配置测试失败。'
    systemctl reload nginx.service
    ss -H -ltn 2>/dev/null | awk '$4 ~ /127\.0\.0\.1:8443$/ {found=1} END {exit !found}' \
        || fail 'Nginx 没有在 127.0.0.1:8443 监听。'
    curl -kfsS --resolve "${CONNECT_DOMAIN}:8443:127.0.0.1" \
        "https://${CONNECT_DOMAIN}:8443/" >/dev/null \
        || fail '本机 Nginx TLS 网站测试失败。'
}

backup_xray_state() {
    local stamp path base
    stamp="$(date +%Y%m%d-%H%M%S)"
    install -d -m 0700 "$BACKUP_ROOT"
    BACKUP_DIR="$(mktemp -d "${BACKUP_ROOT}/install-${stamp}.XXXXXX")"
    chmod 700 "$BACKUP_DIR"
    [[ -x "$XRAY_BIN" ]] && cp -a "$XRAY_BIN" "$BACKUP_DIR/xray.before" || : > "$BACKUP_DIR/no-xray.before"
    [[ -f "$XRAY_CONFIG" ]] && cp -a "$XRAY_CONFIG" "$BACKUP_DIR/config.json.before" || : > "$BACKUP_DIR/no-config.before"
    [[ -d "$XRAY_ASSET_DIR" ]] && cp -a "$XRAY_ASSET_DIR" "$BACKUP_DIR/share.before" || : > "$BACKUP_DIR/no-share.before"
    [[ -f "$STATE_FILE" ]] && cp -a "$STATE_FILE" "$BACKUP_DIR/state.json.before" || : > "$BACKUP_DIR/no-state.before"
    [[ -d "$SHARE_DIR" ]] && cp -a "$SHARE_DIR" "$BACKUP_DIR/share-links.before" || : > "$BACKUP_DIR/no-share-links.before"

    mkdir -p "$BACKUP_DIR/systemd"
    for path in /etc/systemd/system/xray.service /etc/systemd/system/xray@.service \
                /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d; do
        base="${path##*/}"
        if [[ -e "$path" ]]; then
            cp -a "$path" "$BACKUP_DIR/systemd/${base}.before"
        else
            : > "$BACKUP_DIR/systemd/${base}.absent"
        fi
    done
    systemctl is-active --quiet xray.service && XRAY_WAS_ACTIVE=1 || XRAY_WAS_ACTIVE=0
}

restore_xray_state() {
    local path base
    [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] || return 0
    err '正在尝试恢复安装前的 Xray 文件。'
    systemctl stop xray.service >/dev/null 2>&1 || true
    if [[ -f "$BACKUP_DIR/xray.before" ]]; then
        install -D -m 0755 "$BACKUP_DIR/xray.before" "$XRAY_BIN"
    elif [[ -f "$BACKUP_DIR/no-xray.before" ]]; then
        rm -f "$XRAY_BIN"
    fi
    if [[ -f "$BACKUP_DIR/config.json.before" ]]; then
        install -d "$(dirname "$XRAY_CONFIG")"
        cp -a "$BACKUP_DIR/config.json.before" "$XRAY_CONFIG"
    elif [[ -f "$BACKUP_DIR/no-config.before" ]]; then
        rm -f "$XRAY_CONFIG"
    fi
    if [[ -d "$BACKUP_DIR/share.before" ]]; then
        rm -rf "$XRAY_ASSET_DIR"
        cp -a "$BACKUP_DIR/share.before" "$XRAY_ASSET_DIR"
    elif [[ -f "$BACKUP_DIR/no-share.before" ]]; then
        rm -rf "$XRAY_ASSET_DIR"
    fi
    if [[ -f "$BACKUP_DIR/state.json.before" ]]; then
        install -D -o root -g root -m 0600 "$BACKUP_DIR/state.json.before" "$STATE_FILE"
    elif [[ -f "$BACKUP_DIR/no-state.before" ]]; then
        rm -f "$STATE_FILE"
    fi
    if [[ -d "$BACKUP_DIR/share-links.before" ]]; then
        rm -rf "$SHARE_DIR"
        cp -a "$BACKUP_DIR/share-links.before" "$SHARE_DIR"
    elif [[ -f "$BACKUP_DIR/no-share-links.before" ]]; then
        rm -rf "$SHARE_DIR"
    fi

    for path in /etc/systemd/system/xray.service /etc/systemd/system/xray@.service \
                /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d; do
        base="${path##*/}"
        rm -rf "$path"
        if [[ -e "$BACKUP_DIR/systemd/${base}.before" ]]; then
            cp -a "$BACKUP_DIR/systemd/${base}.before" "$path"
        fi
    done
    systemctl daemon-reload >/dev/null 2>&1 || true
    if [[ "$XRAY_WAS_ACTIVE" -eq 1 ]]; then
        systemctl restart xray.service >/dev/null 2>&1 || true
    else
        systemctl stop xray.service >/dev/null 2>&1 || true
    fi
}

install_or_update_xray() {
    log '下载 XTLS 官方安装器，安装/更新到最新正式版。'
    INSTALLER_FILE="${TMP_DIR}/install-release.sh"
    curl -fL --retry 3 --connect-timeout 10 "$XRAY_INSTALLER_URL" -o "$INSTALLER_FILE"
    chmod 700 "$INSTALLER_FILE"

    XRAY_CHANGED=1
    local -a args
    args=(install --without-geodata --manually-restart-later)
    # Preserve an existing systemd unit and its customisations on upgrades.
    [[ -f /etc/systemd/system/xray.service ]] && args+=(--no-update-service)
    bash "$INSTALLER_FILE" "${args[@]}"
    [[ -x "$XRAY_BIN" ]] || fail '官方安装器完成后没有找到 /usr/local/bin/xray。'

    # The official installer may start a first-install service; stop it until
    # the completed config has passed xray run -test.
    systemctl stop xray.service >/dev/null 2>&1 || true
    local version_line
    version_line="$(xray_version_line)" || fail '无法读取 Xray 版本。'
    log "当前 Xray：${version_line}"
    version_at_least "$version_line" "$XRAY_MIN_VERSION" || fail "Xray 版本低于最低要求 ${XRAY_MIN_VERSION}。"

    log '更新 GeoIP Full / GeoSite Expanded 数据，供中国大陆拦截规则使用。'
    bash "$INSTALLER_FILE" update-geodata
}

load_or_create_state() {
    if [[ -s "$STATE_FILE" ]]; then
        log '读取现有密钥和 UUID；不会重新生成或丢弃已有账号。'
        python3 - "$STATE_FILE" <<'PYCODE'
import json, sys
x = json.load(open(sys.argv[1], encoding='utf-8'))
for key in ('privateKey', 'publicKey', 'shortId', 'clients'):
    if key not in x:
        raise SystemExit('state.json 缺少字段：' + key)
if not isinstance(x['clients'], list):
    raise SystemExit('state.json clients 格式错误')
if not x['clients']:
    raise SystemExit('state.json 没有客户端账号')
PYCODE
        chmod 600 "$STATE_FILE"
        return
    fi

    if managed_tag_exists; then
        fail '发现已有本项目 inbound tag，但缺少 state.json。为避免丢失原 UUID/密钥，请先恢复 /root/vless-reality/state.json。'
    fi
    if [[ -s "$XRAY_CONFIG" ]] && python3 - "$XRAY_CONFIG" "$LEGACY_TAG" <<'PYCODE'
import json, sys
cfg = json.load(open(sys.argv[1], encoding='utf-8'))
raise SystemExit(0 if any(isinstance(x, dict) and x.get('tag') == sys.argv[2] for x in cfg.get('inbounds', [])) else 1)
PYCODE
    then
        fail "发现旧版 tag=${LEGACY_TAG}。当前脚本不会自动迁移旧版节点身份；请先备份并执行专门迁移，避免更换 UUID/REALITY 密钥。"
    fi

    log '首次生成 REALITY X25519 密钥与 shortId。'
    "$XRAY_BIN" x25519 > "${TMP_DIR}/x25519.txt" 2>&1 \
        || { cat "${TMP_DIR}/x25519.txt" >&2; fail 'xray x25519 执行失败。'; }
    python3 - "${TMP_DIR}/x25519.txt" "$STATE_FILE" <<'PYCODE'
import json, re, secrets, sys
text = open(sys.argv[1], encoding='utf-8', errors='replace').read()
values = {}
for line in text.splitlines():
    m = re.match(r'\s*([^:]+):\s*(\S+)\s*$', line)
    if not m:
        continue
    key = re.sub(r'[^a-z]', '', m.group(1).lower())
    value = m.group(2)
    if key in ('privatekey', 'private'):
        values['privateKey'] = value
    elif key in ('password', 'passwordpublickey', 'publickey', 'public'):
        values['publicKey'] = value
if not values.get('privateKey') or not values.get('publicKey'):
    raise SystemExit('无法解析 xray x25519 的 PrivateKey / Password(PublicKey) 输出')
values.update(shortId=secrets.token_hex(8), clients=[])
with open(sys.argv[2], 'w', encoding='utf-8') as f:
    json.dump(values, f, ensure_ascii=False, indent=2)
    f.write('\n')
PYCODE
    chmod 600 "$STATE_FILE"
}

reconcile_existing_clients() {
    [[ -s "$XRAY_CONFIG" ]] || return 0
    python3 - "$XRAY_CONFIG" "$STATE_FILE" "$TAG4" "$TAG6" <<'PYCODE'
import json, sys
config_path, state_path, *tags = sys.argv[1:]
try:
    cfg = json.load(open(config_path, encoding='utf-8'))
except Exception:
    raise SystemExit(0)
state = json.load(open(state_path, encoding='utf-8'))
ids = {c.get('id') for c in state['clients'] if isinstance(c, dict)}
for inbound in cfg.get('inbounds', []):
    if not isinstance(inbound, dict) or inbound.get('tag') not in tags:
        continue
    reality = inbound.get('streamSettings', {}).get('realitySettings', {})
    if reality.get('privateKey') and reality['privateKey'] != state['privateKey']:
        raise SystemExit('现有受管入站的 REALITY privateKey 与 state.json 不一致；停止以避免更换节点身份。')
    if reality.get('shortIds') and state['shortId'] not in reality['shortIds']:
        raise SystemExit('现有受管入站的 shortIds 与 state.json 不一致；停止以避免更换节点身份。')
    for client in inbound.get('settings', {}).get('clients', []):
        uid = client.get('id') if isinstance(client, dict) else None
        if uid and uid not in ids:
            number = len(state['clients']) + 1
            email = client.get('email', f'imported-{number}@vless.local')
            state['clients'].append({'id': uid, 'email': email, 'remark': email})
            ids.add(uid)
with open(state_path, 'w', encoding='utf-8') as f:
    json.dump(state, f, ensure_ascii=False, indent=2)
    f.write('\n')
PYCODE
    chmod 600 "$STATE_FILE"
}

extend_client_state() {
    local count prefix
    count="$(ask '客户端 UUID 总数（1–100；已有账号会保留，不会自动删除）' '1')"
    [[ "$count" =~ ^[0-9]+$ ]] && (( 10#$count >= 1 && 10#$count <= 100 )) || fail '账号数量必须是 1–100。'
    prefix="$(ask '客户端备注前缀' 'VPS')"
    prefix="$(printf '%s' "$prefix" | tr -cd 'A-Za-z0-9_-')"
    [[ -n "$prefix" ]] || fail '备注前缀不能为空。'
    python3 - "$STATE_FILE" "$count" "$prefix" <<'PYCODE'
import json, sys, uuid
path, count, prefix = sys.argv[1], int(sys.argv[2]), sys.argv[3]
state = json.load(open(path, encoding='utf-8'))
clients = state['clients']
while len(clients) < count:
    n = len(clients) + 1
    clients.append({'id': str(uuid.uuid4()), 'email': f'{prefix}-{n:02d}@vless.local', 'remark': f'{prefix}-{n:02d}'})
state['clients'] = clients
with open(path, 'w', encoding='utf-8') as f:
    json.dump(state, f, ensure_ascii=False, indent=2)
    f.write('\n')
PYCODE
    chmod 600 "$STATE_FILE"
}

build_xray_config() {
    XRAY_CONFIG_TMP="${TMP_DIR}/config.json"
    python3 - "$XRAY_CONFIG" "$XRAY_CONFIG_TMP" "$STATE_FILE" "$FAMILY" "$CONNECT_DOMAIN" "$TAG4" "$TAG6" "$REALITY_MIN_CLIENT_VERSION" <<'PYCODE'
import copy, json, os, re, sys
src, out, state_path, family, domain, tag4, tag6, baseline = sys.argv[1:]

def version_tuple(value, label):
    if not isinstance(value, str) or not re.fullmatch(r'\d+\.\d+\.\d+', value):
        raise SystemExit(f'{label} 版本格式无效：{value!r}；要求 x.y.z')
    parts = tuple(int(x) for x in value.split('.'))
    if any(x > 255 for x in parts):
        raise SystemExit(f'{label} 版本段超出范围：{value}')
    return parts

baseline_tuple = version_tuple(baseline, '内置最低')
if os.path.exists(src):
    try:
        cfg = json.load(open(src, encoding='utf-8'))
    except Exception as exc:
        raise SystemExit(f'现有 Xray 配置不是合法 JSON，拒绝覆盖：{exc}')
else:
    cfg = {}
if not isinstance(cfg, dict):
    raise SystemExit('Xray 配置根节点必须是 JSON object')
if 'inbounds' not in cfg:
    cfg['inbounds'] = []
if not isinstance(cfg['inbounds'], list):
    raise SystemExit('现有 inbounds 不是数组，拒绝修改')
if 'outbounds' not in cfg:
    cfg['outbounds'] = []
if not isinstance(cfg['outbounds'], list):
    raise SystemExit('现有 outbounds 不是数组，拒绝修改')

state = json.load(open(state_path, encoding='utf-8'))
clients = []
for item in state['clients']:
    if not isinstance(item, dict) or not item.get('id'):
        raise SystemExit('state.json 中存在无效客户端记录')
    clients.append({'id': item['id'], 'flow': 'xtls-rprx-vision', 'email': item.get('email', item.get('remark', 'client'))})

managed_tags = {tag4, tag6}
old_minimums = [baseline_tuple]
if state.get('minClientVer'):
    old_minimums.append(version_tuple(state['minClientVer'], 'state.json minClientVer'))
for inbound in cfg['inbounds']:
    if isinstance(inbound, dict) and inbound.get('tag') in managed_tags:
        if inbound.get('protocol') != 'vless':
            raise SystemExit(f"tag {inbound.get('tag')} 已存在但不是 VLESS，拒绝覆盖")
        stream = inbound.get('streamSettings', {})
        if not isinstance(stream, dict) or stream.get('security') != 'reality':
            raise SystemExit(f"tag {inbound.get('tag')} 已存在但不是 REALITY，拒绝覆盖")
        reality = stream.get('realitySettings', {})
        if isinstance(reality, dict) and reality.get('minClientVer'):
            old_minimums.append(version_tuple(reality['minClientVer'], f"tag {inbound.get('tag')} minClientVer"))
minimum = '.'.join(str(x) for x in max(old_minimums))

base_stream = {
    'network': 'raw',
    'security': 'reality',
    'realitySettings': {
        'show': False,
        'target': '127.0.0.1:8443',
        'xver': 0,
        'serverNames': [domain],
        'privateKey': state['privateKey'],
        'shortIds': [state['shortId']],
        'minClientVer': minimum,
    },
}

active_tag = tag6 if family == '2' else tag4
listen = '::' if family in ('2', '3') else '0.0.0.0'
if family == '2':
    base_stream['sockopt'] = {'v6only': True}
elif family == '3':
    # Explicitly request dual-stack rather than relying on the host sysctl.
    base_stream['sockopt'] = {'v6only': False}

found_by_tag = {}
for tag in managed_tags:
    found = [i for i, item in enumerate(cfg['inbounds']) if isinstance(item, dict) and item.get('tag') == tag]
    if len(found) > 1:
        raise SystemExit(f'发现重复的受管 inbound tag：{tag}，拒绝继续')
    if found:
        found_by_tag[tag] = found[0]

cfg['inbounds'] = [item for item in cfg['inbounds']
                   if not (isinstance(item, dict) and item.get('tag') in managed_tags and item.get('tag') != active_tag)]
item = {
    'tag': active_tag,
    'listen': listen,
    'port': 443,
    'protocol': 'vless',
    'settings': {'clients': copy.deepcopy(clients), 'decryption': 'none'},
    'streamSettings': copy.deepcopy(base_stream),
    'sniffing': {
        'enabled': True,
        'destOverride': ['http', 'tls', 'quic'],
        'routeOnly': True,
    },
}
if active_tag in found_by_tag:
    current_index = next(i for i, old in enumerate(cfg['inbounds'])
                         if isinstance(old, dict) and old.get('tag') == active_tag)
    cfg['inbounds'][current_index] = item
else:
    cfg['inbounds'].append(item)

non_block_outbounds = [x for x in cfg['outbounds'] if isinstance(x, dict) and x.get('tag') != 'block-cn']
if not non_block_outbounds:
    direct = next((x for x in cfg['outbounds'] if isinstance(x, dict) and x.get('tag') == 'direct'), None)
    if direct is None:
        cfg['outbounds'].insert(0, {'tag': 'direct', 'protocol': 'freedom', 'settings': {}})
    elif direct.get('protocol') != 'freedom':
        raise SystemExit('现有 direct outbound 不是 freedom，拒绝覆盖')

block_outbounds = [i for i, x in enumerate(cfg['outbounds']) if isinstance(x, dict) and x.get('tag') == 'block-cn']
if len(block_outbounds) > 1:
    raise SystemExit('发现多个 block-cn outbound，拒绝猜测哪个由本项目管理')
block = {'tag': 'block-cn', 'protocol': 'blackhole', 'settings': {}}
if block_outbounds:
    old = cfg['outbounds'][block_outbounds[0]]
    if old.get('protocol') != 'blackhole':
        raise SystemExit('现有 block-cn outbound 不是 blackhole，拒绝覆盖')
    cfg['outbounds'] = [x for x in cfg['outbounds']
                        if not (isinstance(x, dict) and x.get('tag') == 'block-cn')]
    cfg['outbounds'].append(block)
else:
    cfg['outbounds'].append(block)

routing = cfg.setdefault('routing', {})
if not isinstance(routing, dict):
    raise SystemExit('现有 routing 不是 object，拒绝修改')
if routing.get('script'):
    raise SystemExit('现有 routing.script 正在接管路由；为避免中国大陆拦截规则失效，拒绝自动合并。')
strategy = routing.get('domainStrategy', 'AsIs')
if strategy not in (None, '', 'AsIs', 'IPIfNonMatch', 'IPOnDemand'):
    raise SystemExit(f'不支持当前 routing.domainStrategy：{strategy}')
routing['domainStrategy'] = 'IPOnDemand'
rules = routing.setdefault('rules', [])
if not isinstance(rules, list):
    raise SystemExit('现有 routing.rules 不是数组，拒绝修改')

def is_our_cn_rule(rule):
    if not isinstance(rule, dict) or rule.get('outboundTag') != 'block-cn':
        return False
    tags = rule.get('inboundTag', []) or []
    if isinstance(tags, str):
        tags = [tags]
    domains = rule.get('domain') or []
    ips = rule.get('ip') or []
    if isinstance(domains, str):
        domains = [domains]
    if isinstance(ips, str):
        ips = [ips]
    if not isinstance(tags, list) or not isinstance(domains, list) or not isinstance(ips, list):
        return False
    return bool(tags) and set(tags).issubset(managed_tags) and ('geosite:cn' in domains or 'geoip:cn' in ips)

rules = [rule for rule in rules if not is_our_cn_rule(rule)]
cn_rules = [
    {'type': 'field', 'inboundTag': [active_tag], 'domain': ['geosite:cn'], 'outboundTag': 'block-cn'},
    {'type': 'field', 'inboundTag': [active_tag], 'ip': ['geoip:cn'], 'outboundTag': 'block-cn'},
]
routing['rules'] = cn_rules + rules

with open(out, 'w', encoding='utf-8') as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write('\n')
print(f'minClientVer={minimum}')
print('routing.domainStrategy=IPOnDemand')
print('target=127.0.0.1:8443')
print('serverName=' + domain)
PYCODE
}

install_firewall() {
    log "安装独立 iptables 链：放行 TCP ${SSH_PORT}/80/443，阻断 ping；不修改 UDP 443。"
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        fail '检测到 UFW 正在运行。为避免绕过或破坏现有防火墙，请先明确统一防火墙管理方式。'
    fi
    if systemctl is-active --quiet firewalld.service 2>/dev/null; then
        fail '检测到 firewalld 正在运行。为避免与 iptables 规则冲突，请先明确统一防火墙管理方式。'
    fi
    printf '%s\n' "$SSH_PORT" > "${STATE_DIR}/ssh-port"
    chmod 600 "${STATE_DIR}/ssh-port"
    cat > "$FW_SCRIPT" <<'FW'
#!/usr/bin/env bash
set -euo pipefail
SSH_PORT_FILE=/root/vless-reality/ssh-port
[[ -s "$SSH_PORT_FILE" ]] || { echo 'SSH port file missing' >&2; exit 1; }
SSH_PORT="$(cat "$SSH_PORT_FILE")"
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] && (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || { echo 'Invalid SSH port' >&2; exit 1; }
apply_family() {
    local bin="$1" chain="VLESS_REALITY_IN"
    command -v "$bin" >/dev/null 2>&1 || { [[ "$bin" == ip6tables ]] && return 0; echo "$bin not found" >&2; return 1; }
    "$bin" -S INPUT >/dev/null 2>&1 || { [[ "$bin" == ip6tables ]] && return 0; echo "$bin INPUT chain unavailable" >&2; return 1; }
    if ! "$bin" -S "$chain" >/dev/null 2>&1; then
        "$bin" -N "$chain"
    else
        if ! { "$bin" -S "$chain" | grep -q -- '--comment vless-reality-managed-chain-v3' || "$bin" -S "$chain" | grep -q -- '--comment vless-reality-managed-chain-v2'; }; then
            echo "Refusing to flush unowned chain $chain in $bin" >&2
            return 1
        fi
    fi
    "$bin" -F "$chain"
    "$bin" -A "$chain" -p tcp --dport "$SSH_PORT" -m comment --comment 'vless-reality-ssh' -j ACCEPT
    "$bin" -A "$chain" -p tcp --dport 80 -m comment --comment 'vless-reality-acme-http-80' -j ACCEPT
    "$bin" -A "$chain" -p tcp --dport 443 -m comment --comment 'vless-reality-tcp-443' -j ACCEPT
    "$bin" -A "$chain" -m comment --comment 'vless-reality-managed-chain-v3' -j RETURN
    # Append the jump so pre-existing explicit deny/allow rules retain priority.
    # The chain only explicitly accepts these TCP ports; all other packets
    # RETURN to the existing INPUT rules and policy (it does not set DROP).
    "$bin" -C INPUT -j "$chain" 2>/dev/null || "$bin" -A INPUT -j "$chain"
    if [[ "$bin" == iptables ]]; then
        "$bin" -C INPUT -p icmp --icmp-type echo-request -m comment --comment 'vless-reality-drop-ping' -j DROP 2>/dev/null || \
            "$bin" -I INPUT 1 -p icmp --icmp-type echo-request -m comment --comment 'vless-reality-drop-ping' -j DROP
    else
        "$bin" -C INPUT -p ipv6-icmp --icmpv6-type echo-request -m comment --comment 'vless-reality-drop-ping6' -j DROP 2>/dev/null || \
            "$bin" -I INPUT 1 -p ipv6-icmp --icmpv6-type echo-request -m comment --comment 'vless-reality-drop-ping6' -j DROP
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
}

install_update_timer() {
    log '配置每周自动更新 Xray 与 Geo 数据。'
    cat > "$UPDATE_SCRIPT" <<'UPD'
#!/usr/bin/env bash
set -Eeuo pipefail
XRAY_BIN=/usr/local/bin/xray
XRAY_CONFIG=/usr/local/etc/xray/config.json
XRAY_ASSET_DIR=/usr/local/share/xray
INSTALLER_URL=https://github.com/XTLS/Xray-install/raw/main/install-release.sh
STATE_DIR=/root/vless-reality
BACKUP_ROOT="$STATE_DIR/backups"
MIN_VERSION=26.9.8
STAMP="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_ROOT"
BACKUP="$(mktemp -d "$BACKUP_ROOT/update-${STAMP}.XXXXXX")"
chmod 700 "$BACKUP"
[[ -x "$XRAY_BIN" ]] || { echo 'Xray binary missing' >&2; exit 1; }
WAS_ACTIVE=0
systemctl is-active --quiet xray.service && WAS_ACTIVE=1 || true
cp -a "$XRAY_BIN" "$BACKUP/xray.before"
[[ -f "$XRAY_CONFIG" ]] && cp -a "$XRAY_CONFIG" "$BACKUP/config.json.before"
[[ -d "$XRAY_ASSET_DIR" ]] && cp -a "$XRAY_ASSET_DIR" "$BACKUP/share.before"
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
rollback() {
    echo 'Update failed; rolling back Xray binary, config and Geo data.' >&2
    systemctl stop xray.service >/dev/null 2>&1 || true
    install -m 0755 "$BACKUP/xray.before" "$XRAY_BIN"
    [[ -f "$BACKUP/config.json.before" ]] && cp -a "$BACKUP/config.json.before" "$XRAY_CONFIG"
    if [[ -d "$BACKUP/share.before" ]]; then
        rm -rf "$XRAY_ASSET_DIR"
        cp -a "$BACKUP/share.before" "$XRAY_ASSET_DIR"
    fi
    if [[ "$WAS_ACTIVE" == 1 ]]; then
        systemctl start xray.service >/dev/null 2>&1 || true
    else
        systemctl stop xray.service >/dev/null 2>&1 || true
    fi
}
curl -fL --retry 3 --connect-timeout 10 "$INSTALLER_URL" -o "$TMP/install-release.sh"
chmod 700 "$TMP/install-release.sh"
ARGS=(install --without-geodata --manually-restart-later)
[[ -f /etc/systemd/system/xray.service ]] && ARGS+=(--no-update-service)
if ! bash "$TMP/install-release.sh" "${ARGS[@]}"; then
    rollback; exit 1
fi
if ! bash "$TMP/install-release.sh" update-geodata; then
    rollback; exit 1
fi
VERSION_OUTPUT="$("$XRAY_BIN" version 2>&1)" || { rollback; exit 1; }
VERSION_LINE="${VERSION_OUTPUT%%$'\n'*}"
python3 - "$VERSION_LINE" "$MIN_VERSION" <<'PYVER' || { rollback; exit 1; }
import re, sys

def parse(text):
    match = re.search(r'(\d+)\.(\d+)\.(\d+)', text)
    if not match:
        raise SystemExit(1)
    return tuple(map(int, match.groups()))
if parse(sys.argv[1]) < parse(sys.argv[2]):
    raise SystemExit(1)
PYVER
[[ -s /usr/local/share/xray/geoip.dat && -s /usr/local/share/xray/geosite.dat ]] || { rollback; exit 1; }
if ! "$XRAY_BIN" run -test -config "$XRAY_CONFIG"; then
    rollback; exit 1
fi
if [[ "$WAS_ACTIVE" == 1 ]]; then
    if ! systemctl restart xray.service || ! systemctl is-active --quiet xray.service; then
        rollback; exit 1
    fi
else
    systemctl stop xray.service >/dev/null 2>&1 || true
fi
echo "Xray update successful: $VERSION_LINE"
echo "Backup kept at: $BACKUP"
UPD
    chmod 700 "$UPDATE_SCRIPT"

    cat > "$UPDATE_SERVICE" <<EOF
[Unit]
Description=Weekly Xray-core and Geo data update (VLESS REALITY)

[Service]
Type=oneshot
ExecStart=${UPDATE_SCRIPT}
EOF
    cat > "$UPDATE_TIMER" <<'EOF'
[Unit]
Description=Weekly Xray-core and Geo data update timer

[Timer]
OnCalendar=Sun *-*-* 04:20:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now vless-reality-xray-update.timer
}

export_share_links() {
    log '生成客户端 VLESS 分享链接和 PNG 二维码...'

    command -v qrencode >/dev/null 2>&1 || fail '未找到 qrencode，无法生成二维码。'

    python3 - "$STATE_FILE" "$SHARE_DIR" "$CONNECT_DOMAIN" "$FAMILY" "${SERVER_IPV4:-}" "${SERVER_IPV6:-}" "$VLESS_PORT" <<'PYCODE'
import json, os, sys, urllib.parse
state_path, out, domain, family, ip4, ip6, port = sys.argv[1:]
state = json.load(open(state_path, encoding='utf-8'))
os.makedirs(out, mode=0o700, exist_ok=True)
clients = state.get('clients', [])
if not isinstance(clients, list) or not clients:
    raise SystemExit('state.json 中没有客户端账号，无法生成分享链接')
readme = [
    'VLESS + REALITY + Vision share bundle',
    'Client address: VPS public IP (see each generated link filename)',
    f'REALITY SNI: {domain}',
    'REALITY target: 127.0.0.1:8443 (local Nginx)',
    f'Minimum REALITY client version: {state.get("minClientVer", "26.3.27")}',
    f'Client count: {len(clients)}',
    'Keep this directory private.',
    '',
]
hosts = []
if family in ('1', '3') and ip4:
    hosts.append(('IPv4', ip4))
if family in ('2', '3') and ip6:
    hosts.append(('IPv6', ip6))
if not hosts:
    raise SystemExit('没有可用的 VPS 公网 IP，无法生成客户端分享链接')

# Remove only files previously generated by this script. This avoids stale
# QR images from an older account/IP selection while leaving other files alone.
for name in os.listdir(out):
    if name.endswith(('.txt', '.png')) and name != 'README.txt':
        path = os.path.join(out, name)
        if os.path.isfile(path):
            os.remove(path)

used_names = set()
for index, client in enumerate(clients, 1):
    if not isinstance(client, dict) or not client.get('id'):
        raise SystemExit(f'第 {index} 个客户端记录缺少 UUID')
    for label, host in hosts:
        display_host = f'[{host}]' if ':' in host else host
        query = urllib.parse.urlencode([
            ('encryption', 'none'),
            ('flow', 'xtls-rprx-vision'),
            ('security', 'reality'),
            ('sni', domain),
            ('fp', 'chrome'),
            ('pbk', state['publicKey']),
            ('sid', state['shortId']),
            ('type', 'tcp'),
        ])
        remark = client.get('remark') or client.get('email') or f'Client-{index:02d}'
        link = f'vless://{client["id"]}@{display_host}:{port}?{query}#{urllib.parse.quote(remark + "-" + label, safe="")}'
        safe = ''.join(ch if ch.isalnum() or ch in '-_.' else '_' for ch in f'{remark}-{label}')
        if not safe:
            safe = f'Client-{index:02d}-{label}'
        filename = safe
        suffix = 2
        while filename in used_names:
            filename = f'{safe}-{suffix}'
            suffix += 1
        used_names.add(filename)
        with open(os.path.join(out, filename + '.txt'), 'w', encoding='utf-8') as f:
            f.write(link + '\n')
        readme.append(f'{filename}: {link}')

with open(os.path.join(out, 'README.txt'), 'w', encoding='utf-8') as f:
    f.write('\n'.join(readme) + '\n')
PYCODE

    local generated=0 file link png
    while IFS= read -r -d '' file; do
        link="$(cat "$file")"
        png="${file%.txt}.png"
        qrencode -o "$png" -s 10 -m 4 -l H "$link" \
            || fail "二维码生成失败：$png"
        [[ -s "$png" ]] || fail "二维码文件为空：$png"
        chmod 600 "$file" "$png"
        generated=$((generated + 1))
    done < <(find "$SHARE_DIR" -maxdepth 1 -type f -name '*.txt' ! -name 'README.txt' -print0)

    (( generated > 0 )) || fail '没有生成任何客户端链接或二维码。'
    [[ -s "$SHARE_DIR/README.txt" ]] || fail '分享目录 README.txt 未生成。'
    chmod 600 "$SHARE_DIR/README.txt"
    chmod 700 "$SHARE_DIR"

    log "已生成 ${generated} 个客户端分享链接及 PNG 二维码："
    find "$SHARE_DIR" -maxdepth 1 -type f \( -name '*.txt' -o -name '*.png' \) \
        ! -name 'README.txt' -printf '  %f\n' | sort
    log "二维码文件目录：${SHARE_DIR}"
}

show_share_qr_codes() {
    local file link count=0
    [[ -t 1 ]] || return 0
    [[ "${SHOW_QR_IN_TERMINAL:-1}" == "1" ]] || return 0
    command -v qrencode >/dev/null 2>&1 || return 0

    printf '\n===== 客户端二维码（终端显示）=====\n'
    while IFS= read -r -d '' file; do
        link="$(cat "$file")"
        printf '\n%s\n' "$(basename "${file%.txt}.png")"
        qrencode -t ANSIUTF8 -m 1 "$link" || warn "终端二维码显示失败，请使用 PNG 文件：${file%.txt}.png"
        count=$((count + 1))
    done < <(find "$SHARE_DIR" -maxdepth 1 -type f -name '*.txt' ! -name 'README.txt' -print0 | sort -z)
    (( count > 0 )) || warn "没有找到可显示的二维码。请检查 ${SHARE_DIR}"
    printf '\nPNG 二维码均保存在：%s\n' "$SHARE_DIR"
    printf '===== 二维码显示结束 =====\n\n'
}
main() {
    check_root_os
    install_dependencies
    install -d -m 0700 "$STATE_DIR" "$BACKUP_ROOT" "$SHARE_DIR"
    TMP_DIR="$(mktemp -d)"

    detect_public_ips
    detect_ssh_port
    collect_inputs
    verify_dns
    check_ports

    backup_xray_state

    # Nginx and the certificate must be ready before Xray points REALITY at it.
    create_nginx_http_config
    issue_certificate
    create_nginx_tls_config

    install_or_update_xray
    load_or_create_state
    reconcile_existing_clients
    extend_client_state
    build_xray_config

    log '执行 Xray 配置测试...'
    "$XRAY_BIN" run -test -config "$XRAY_CONFIG_TMP" || fail 'Xray 配置测试失败；安装事务将恢复原有 Xray 文件。'

    id xray >/dev/null 2>&1 || fail '官方安装器没有创建 xray 系统用户；拒绝写入可能无法被服务读取的配置。'
    install -d -o root -g xray -m 0750 "$(dirname "$XRAY_CONFIG")"
    install -o root -g xray -m 0640 "$XRAY_CONFIG_TMP" "${XRAY_CONFIG}.new"
    mv -f "${XRAY_CONFIG}.new" "$XRAY_CONFIG"

    systemctl enable xray.service >/dev/null 2>&1 || fail '无法启用 xray.service。'
    systemctl restart xray.service || fail 'Xray 启动失败；安装事务将恢复旧配置和旧二进制。请检查 journalctl -u xray。'
    systemctl is-active --quiet xray.service || fail 'Xray 服务未处于 active 状态。'

    install_firewall
    install_update_timer

    # Record the effective, preserved minimum version for the share bundle.
    python3 - "$XRAY_CONFIG" "$STATE_FILE" "$TAG4" "$TAG6" <<'PYCODE'
import json, sys
cfg = json.load(open(sys.argv[1], encoding='utf-8'))
state = json.load(open(sys.argv[2], encoding='utf-8'))
for inbound in cfg.get('inbounds', []):
    if isinstance(inbound, dict) and inbound.get('tag') in sys.argv[3:]:
        state['minClientVer'] = inbound.get('streamSettings', {}).get('realitySettings', {}).get('minClientVer', '26.3.27')
        break
with open(sys.argv[2], 'w', encoding='utf-8') as f:
    json.dump(state, f, ensure_ascii=False, indent=2)
    f.write('\n')
PYCODE
    chmod 600 "$STATE_FILE"
    export_share_links
    XRAY_COMMITTED=1
    show_share_qr_codes

    cat <<EOF

============================================================
VLESS + Vision + REALITY（自有网站 self-steal）配置完成
============================================================

连接域名 / REALITY SNI：${CONNECT_DOMAIN}
REALITY target：${NGINX_TARGET}
Nginx TLS 回落：127.0.0.1:8443
TLS 证书：Let's Encrypt ECDSA P-384（HTTP-01）
监听：TCP ${VLESS_PORT}
客户端最低版本：$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("minClientVer","26.3.27"))' "$STATE_FILE")
大陆目的地址拦截：geosite:cn + geoip:cn -> block-cn（仅本项目 VLESS 入站）
路由解析策略：IPOnDemand
SSH 防火墙放行：TCP ${SSH_PORT}（不会修改 sshd）
Let's Encrypt 验证：TCP 80
UDP 443：完全不检查、不开放、不关闭、不修改
Xray 自动更新：每周日 04:20，随机延迟 30 分钟
配置：${XRAY_CONFIG}
密钥/账号状态：${STATE_FILE}
分享链接与高纠错 PNG 二维码：${SHARE_DIR}
二维码数量：$(find "$SHARE_DIR" -maxdepth 1 -type f -name '*.png' | wc -l)
安装备份：${BACKUP_DIR}

请在云厂商安全组放行 TCP 80、TCP 443 和实际 SSH 端口 TCP ${SSH_PORT}。
Cloudflare 必须保持 DNS only（灰云）。脚本不会调用 CF API，也不会修改 DNS 状态。
大陆拦截只针对经本脚本 VLESS 入站访问中国大陆目的地址的流量，不限制 VPS 自身系统进程。
防火墙链只放行列出的 TCP 端口并 RETURN 其他流量；不会把 INPUT 默认策略改为 DROP。
============================================================
EOF
}

main "$@"
