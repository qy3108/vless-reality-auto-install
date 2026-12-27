#!/usr/bin/env bash
set -Eeuo pipefail

# VLESS + Vision + REALITY; own Nginx fallback; Debian/Ubuntu + systemd.
# QR payload is a standard vless:// share URI (not the server JSON config).

XRAY_INSTALLER_URL='https://github.com/XTLS/Xray-install/raw/main/install-release.sh'
XRAY_BIN='/usr/local/bin/xray'
XRAY_CONFIG='/usr/local/etc/xray/config.json'
XRAY_DATA='/usr/local/share/xray'
XRAY_MIN_VERSION='26.9.9'

STATE_DIR='/root/vless-reality'
STATE_FILE="$STATE_DIR/state.json"
SHARE_DIR="$STATE_DIR/share"
BACKUP_ROOT="$STATE_DIR/backups"

NGINX_HTTP_CONF='/etc/nginx/conf.d/vless-reality-acme-http.conf'
NGINX_TLS_CONF='/etc/nginx/conf.d/vless-reality-fallback.conf'
NGINX_ROOT='/var/www/vless-reality'
NGINX_SSL_ROOT='/etc/nginx/ssl/vless-reality'
ACME_HOME='/root/.acme.sh'
ACME_BIN="$ACME_HOME/acme.sh"

FW_SCRIPT='/usr/local/sbin/vless-reality-firewall'
FW_UNIT='/etc/systemd/system/vless-reality-firewall.service'
UPDATE_SCRIPT='/usr/local/sbin/vless-reality-xray-update'
UPDATE_UNIT='/etc/systemd/system/vless-reality-xray-update.service'
UPDATE_TIMER='/etc/systemd/system/vless-reality-xray-update.timer'

TAG4='vless-reality-v4-in'
TAG6='vless-reality-v6-in'
LEGACY_TAG='vless-in'
EGRESS_TAG='vless-reality-fixed-egress'
VLESS_PORT=443
NGINX_TARGET='127.0.0.1:8443'

TMP_DIR=''
BACKUP_DIR=''
XRAY_CHANGED=0
XRAY_COMMITTED=0
XRAY_WAS_ACTIVE=0
SSH_PORT=''
SERVER_IPV4=''
SERVER_IPV6=''
FAMILY=''
EGRESS_FAMILY=''
EGRESS_STRATEGY=''
DOMAIN=''
EMAIL=''
ACTIVE_TAG=''
XRAY_CONFIG_TMP=''

log()  { printf '\033[32m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[31m[ERROR]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

cleanup() { [[ -z "$TMP_DIR" ]] || rm -rf "$TMP_DIR"; }
on_exit() {
    local rc=$?
    trap - EXIT
    if (( rc != 0 && XRAY_CHANGED == 1 && XRAY_COMMITTED == 0 )); then
        restore_xray || true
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

valid_port() { [[ "${1:-}" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }

normalise_ip() {
    python3 - "$1" "$2" <<'PY'
import ipaddress,sys
try:
    ip=ipaddress.ip_address(sys.argv[1].strip())
except ValueError:
    raise SystemExit(1)
if ip.version != int(sys.argv[2]) or not ip.is_global:
    raise SystemExit(1)
print(ip.compressed)
PY
}

valid_domain() {
    python3 - "$1" <<'PY'
import re,sys
s=sys.argv[1].strip().rstrip('.')
try:
    s=s.encode('idna').decode('ascii')
except Exception:
    raise SystemExit(1)
label=re.compile(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$')
raise SystemExit(0 if len(s)<=253 and len(s.split('.'))>=2 and all(label.fullmatch(x) for x in s.split('.')) else 1)
PY
}

version_at_least() {
    python3 - "$1" "$2" <<'PY'
import re,sys
def v(s):
    m=re.search(r'(\d+)\.(\d+)\.(\d+)',s)
    if not m:
        raise SystemExit(2)
    return tuple(map(int,m.groups()))
raise SystemExit(0 if v(sys.argv[1])>=v(sys.argv[2]) else 1)
PY
}

xray_version_line() {
    # Avoid piping Xray through head: with pipefail, Xray may get SIGPIPE.
    local output
    output="$("$XRAY_BIN" version 2>&1)" || return $?
    printf '%s\n' "${output%%$'\n'*}"
}

check_system() {
    (( EUID == 0 )) || die '请使用 root 运行。'
    [[ -r /etc/os-release ]] || die '无法识别操作系统。'
    . /etc/os-release
    [[ "${ID:-}" == debian || "${ID:-}" == ubuntu || " ${ID_LIKE:-} " == *' debian '* ]] || die '仅支持 Debian / Ubuntu。'
    command -v systemctl >/dev/null 2>&1 || die '需要 systemd。'
}

install_dependencies() {
    log '安装依赖。'
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y curl ca-certificates openssl python3 iproute2 iptables nginx qrencode socat cron util-linux
    unset DEBIAN_FRONTEND
}

detect_ips() {
    SERVER_IPV4="$(curl -4fsS --connect-timeout 5 --max-time 10 https://api.ipify.org 2>/dev/null || true)"
    SERVER_IPV6="$(curl -6fsS --connect-timeout 5 --max-time 10 https://api64.ipify.org 2>/dev/null || true)"
    SERVER_IPV4="$(normalise_ip "$SERVER_IPV4" 4 2>/dev/null || true)"
    SERVER_IPV6="$(normalise_ip "$SERVER_IPV6" 6 2>/dev/null || true)"
    [[ -n "$SERVER_IPV4" || -n "$SERVER_IPV6" ]] || die '没有检测到 VPS 公网 IPv4 或 IPv6。'
    [[ -n "$SERVER_IPV4" ]] && log "公网 IPv4：$SERVER_IPV4" || warn '未检测到公网 IPv4。'
    [[ -n "$SERVER_IPV6" ]] && log "公网 IPv6：$SERVER_IPV6" || warn '未检测到公网 IPv6。'
}

detect_ssh_port() {
    local detected=''
    [[ -n "${SSH_CONNECTION:-}" ]] && detected="${SSH_CONNECTION##* }"
    if ! valid_port "${detected:-}" && command -v sshd >/dev/null 2>&1; then
        detected="$(sshd -T 2>/dev/null | awk '$1=="port" {print $2; exit}' || true)"
    fi
    detected="${detected:-22}"
    SSH_PORT="$(ask '确认当前 SSH TCP 端口（脚本不修改 sshd）' "${SSH_PORT:-$detected}")"
    valid_port "$SSH_PORT" || die 'SSH 端口必须为 1–65535。'
}

collect_inputs() {
    local default_family=3
    [[ -n "$SERVER_IPV4" && -z "$SERVER_IPV6" ]] && default_family=1
    [[ -z "$SERVER_IPV4" && -n "$SERVER_IPV6" ]] && default_family=2
    cat <<'EOF'

选择 Xray TCP 443 监听方式：
  1) IPv4
  2) IPv6
  3) IPv4 + IPv6 双栈

EOF
    FAMILY="$(ask '选择 1/2/3' "$default_family")"
    case "$FAMILY" in 1|2|3) ;; *) die '只能选择 1、2 或 3。' ;; esac

    if [[ "$FAMILY" == 1 || "$FAMILY" == 3 ]]; then
        [[ -n "$SERVER_IPV4" ]] || die 'VPS 没有公网 IPv4。'
        SERVER_IPV4="$(normalise_ip "$(ask '确认 VPS 公网 IPv4' "$SERVER_IPV4")" 4)" || die 'IPv4 无效。'
    else
        SERVER_IPV4=''
    fi
    if [[ "$FAMILY" == 2 || "$FAMILY" == 3 ]]; then
        [[ -n "$SERVER_IPV6" ]] || die 'VPS 没有公网 IPv6。'
        SERVER_IPV6="$(normalise_ip "$(ask '确认 VPS 公网 IPv6' "$SERVER_IPV6")" 6)" || die 'IPv6 无效。'
    else
        SERVER_IPV6=''
    fi

    case "$FAMILY" in
        1) EGRESS_FAMILY=4 ;;
        2) EGRESS_FAMILY=6 ;;
        3)
            cat <<'EOF'

双栈模式下，VLESS 连接目标网站时固定使用哪一种出站地址族？
  4) 固定 IPv4（默认）
  6) 固定 IPv6

EOF
            EGRESS_FAMILY="$(ask '选择 VLESS 固定出站地址族 4/6' '4')"
            [[ "$EGRESS_FAMILY" == 4 || "$EGRESS_FAMILY" == 6 ]] || die '双栈出站只能选择 4 或 6。'
            [[ "$EGRESS_FAMILY" == 4 && -n "$SERVER_IPV4" ]] || [[ "$EGRESS_FAMILY" == 6 && -n "$SERVER_IPV6" ]] || die '所选出站地址族没有对应公网地址。'
            ;;
    esac
    [[ "$EGRESS_FAMILY" == 4 ]] && EGRESS_STRATEGY='ForceIPv4' || EGRESS_STRATEGY='ForceIPv6'

    DOMAIN="$(ask '输入 CF 二级域名/SNI（必须 DNS only 灰云）')"
    DOMAIN="${DOMAIN,,}"; DOMAIN="${DOMAIN%.}"
    valid_domain "$DOMAIN" || die '域名格式不正确。'
    DOMAIN="$(python3 -c 'import sys;print(sys.argv[1].encode("idna").decode("ascii").lower())' "$DOMAIN")"
    EMAIL="$(ask '证书通知邮箱（可留空）' '')"
    [[ -z "$EMAIL" || "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die '邮箱格式不正确。'
}

verify_dns() {
    log '验证域名 DNS 与 VPS 公网地址一致。'
    python3 - "$DOMAIN" "$FAMILY" "$SERVER_IPV4" "$SERVER_IPV6" <<'PY' || die 'DNS 检查失败：请确认 CF 灰云以及 A/AAAA 地址。'
import socket,sys
name,fam,ip4,ip6=sys.argv[1:]
def resolve(af):
    try:
        return {x[4][0].split('%')[0] for x in socket.getaddrinfo(name,None,af,socket.SOCK_STREAM)}
    except OSError:
        return set()
a=resolve(socket.AF_INET); aaaa=resolve(socket.AF_INET6)
print('A    :',', '.join(sorted(a)) or '无')
print('AAAA :',', '.join(sorted(aaaa)) or '无')
if fam in ('1','3') and a!={ip4}:
    raise SystemExit('A 记录必须只指向 VPS IPv4')
if fam in ('2','3') and aaaa!={ip6}:
    raise SystemExit('AAAA 记录必须只指向 VPS IPv6')
if fam=='1' and aaaa:
    raise SystemExit('IPv4 模式请删除 AAAA 记录或选择双栈')
if fam=='2' and a:
    raise SystemExit('IPv6 模式请删除 A 记录或选择双栈')
PY
}

preflight() {
    local p line
    for p in 80 443 8443; do
        line="$(ss -H -ltnp 2>/dev/null | awk -v p=":$p" '$4 ~ (p "$")' || true)"
        [[ -z "$line" ]] && continue
        if [[ "$p" == 80 || "$p" == 8443 ]]; then
            grep -q nginx <<<"$line" || die "TCP $p 已被其他程序占用：$line"
            if [[ "$p" == 8443 && ! -f "$NGINX_TLS_CONF" ]]; then
                die 'TCP 8443 已由其他 Nginx 配置占用，拒绝覆盖。'
            fi
        else
            grep -q xray <<<"$line" || die "TCP 443 已被其他程序占用：$line"
            [[ -s "$XRAY_CONFIG" ]] || die '现有 Xray 占用 443，但配置文件不存在。'
            python3 - "$XRAY_CONFIG" "$TAG4" "$TAG6" <<'PY' || die '现有 Xray 443 入站不是本项目管理的 tag，拒绝覆盖。'
import json,sys
c=json.load(open(sys.argv[1])); tags=set(sys.argv[2:])
items=[x for x in c.get('inbounds',[]) if isinstance(x,dict) and int(x.get('port',0))==443]
if not items or any(x.get('tag') not in tags for x in items):
    raise SystemExit(1)
PY
        fi
    done
    if [[ -s "$XRAY_CONFIG" ]]; then
        if python3 - "$XRAY_CONFIG" "$LEGACY_TAG" <<'PY'
import json,sys
c=json.load(open(sys.argv[1]))
raise SystemExit(0 if any(isinstance(x,dict) and x.get('tag')==sys.argv[2] for x in c.get('inbounds',[])) else 1)
PY
        then
            die "发现旧版 tag=${LEGACY_TAG}。为避免更换节点身份，请先单独迁移旧配置。"
        fi
    fi
    log "SSH TCP ${SSH_PORT} 将加入防火墙放行链；脚本不会修改 sshd。"
}

backup_xray() {
    local p b
    install -d -m 0700 "$BACKUP_ROOT"
    BACKUP_DIR="$(mktemp -d "$BACKUP_ROOT/install-$(date +%Y%m%d-%H%M%S).XXXXXX")"
    chmod 700 "$BACKUP_DIR"
    for p in "$XRAY_BIN" "$XRAY_CONFIG" "$STATE_FILE"; do
        b="${p##*/}"
        [[ -e "$p" ]] && cp -a "$p" "$BACKUP_DIR/$b.before" || : > "$BACKUP_DIR/$b.absent"
    done
    [[ -d "$XRAY_DATA" ]] && cp -a "$XRAY_DATA" "$BACKUP_DIR/xray-data.before" || : > "$BACKUP_DIR/xray-data.absent"
    [[ -d "$SHARE_DIR" ]] && cp -a "$SHARE_DIR" "$BACKUP_DIR/share.before" || : > "$BACKUP_DIR/share.absent"
    for p in /etc/systemd/system/xray.service /etc/systemd/system/xray@.service /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d; do
        b="$(echo "$p" | sed 's#/#_#g')"
        [[ -e "$p" ]] && cp -a "$p" "$BACKUP_DIR/$b.before" || : > "$BACKUP_DIR/$b.absent"
    done
    systemctl is-active --quiet xray.service && XRAY_WAS_ACTIVE=1 || XRAY_WAS_ACTIVE=0
}

restore_xray() {
    local p b
    [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] || return 0
    err '恢复安装前的 Xray 文件。'
    systemctl stop xray.service >/dev/null 2>&1 || true
    if [[ -f "$BACKUP_DIR/xray.before" ]]; then
        install -d "$(dirname "$XRAY_BIN")"
        cp -a "$BACKUP_DIR/xray.before" "$XRAY_BIN"
        chmod 0755 "$XRAY_BIN" || warn "无法恢复 Xray 可执行权限：$XRAY_BIN"
    elif [[ -f "$BACKUP_DIR/xray.absent" ]]; then
        rm -f "$XRAY_BIN"
    fi

    if [[ -f "$BACKUP_DIR/state.json.before" ]]; then
        install -D -o root -g root -m 0600 "$BACKUP_DIR/state.json.before" "$STATE_FILE"
    elif [[ -f "$BACKUP_DIR/state.json.absent" ]]; then
        rm -f "$STATE_FILE"
    fi
    if [[ -f "$BACKUP_DIR/config.json.before" ]]; then
        install -d "$(dirname "$XRAY_CONFIG")"
        cp -a "$BACKUP_DIR/config.json.before" "$XRAY_CONFIG"
    elif [[ -f "$BACKUP_DIR/config.json.absent" ]]; then
        rm -f "$XRAY_CONFIG"
    fi
    if [[ -d "$BACKUP_DIR/xray-data.before" ]]; then
        rm -rf "$XRAY_DATA"; cp -a "$BACKUP_DIR/xray-data.before" "$XRAY_DATA"
    elif [[ -f "$BACKUP_DIR/xray-data.absent" ]]; then
        rm -rf "$XRAY_DATA"
    fi
    if [[ -d "$BACKUP_DIR/share.before" ]]; then
        rm -rf "$SHARE_DIR"; cp -a "$BACKUP_DIR/share.before" "$SHARE_DIR"
    elif [[ -f "$BACKUP_DIR/share.absent" ]]; then
        rm -rf "$SHARE_DIR"
    fi
    for p in /etc/systemd/system/xray.service /etc/systemd/system/xray@.service /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d; do
        b="$(echo "$p" | sed 's#/#_#g')"; rm -rf "$p"
        [[ -e "$BACKUP_DIR/$b.before" ]] && cp -a "$BACKUP_DIR/$b.before" "$p"
    done
    systemctl daemon-reload >/dev/null 2>&1 || true
    if (( XRAY_WAS_ACTIVE )); then systemctl restart xray.service >/dev/null 2>&1 || true; fi
}

configure_nginx_http() {
    local listen candidate
    case "$FAMILY" in
        1) listen='    listen 0.0.0.0:80;' ;;
        2) listen='    listen [::]:80 ipv6only=on;' ;;
        3) listen=$'    listen 0.0.0.0:80;\n    listen [::]:80 ipv6only=on;' ;;
    esac
    while IFS= read -r -d '' candidate; do
        [[ "$candidate" == "$NGINX_HTTP_CONF" || "$candidate" == "$NGINX_TLS_CONF" ]] && continue
        if grep -Fq "$DOMAIN" "$candidate"; then
            die "其他 Nginx 配置可能已使用域名 ${DOMAIN}：${candidate}；请先检查冲突。"
        fi
    done < <(find -L /etc/nginx -type f \( -name '*.conf' -o -path '*/sites-enabled/*' \) -print0 2>/dev/null)
    install -d -m 0755 "$NGINX_ROOT/.well-known/acme-challenge"
    cat > "$NGINX_HTTP_CONF" <<EOF
# Managed by vless-reality-auto-install.sh
server {
${listen}
    server_name ${DOMAIN};
    location ^~ /.well-known/acme-challenge/ {
        root ${NGINX_ROOT};
        default_type text/plain;
        try_files \$uri =404;
    }
    location / { return 404; }
}
EOF
    nginx -t || die 'Nginx HTTP 配置测试失败。'
    systemctl enable --now nginx.service
    systemctl reload nginx.service
}

install_acme_sh() {
    local core="$TMP_DIR/acme.sh"
    local source_dir="$TMP_DIR/acme.sh-source"
    local url source_version downloaded=0 bytes first_line

    # This project uses HTTP-01 webroot only. Download the official acme.sh
    # core script directly; avoid GitHub archive/codeload endpoints which may
    # return HTML/error bodies on some VPS networks despite HTTP 200 responses.
    for url in \
        'https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh' \
        'https://cdn.jsdelivr.net/gh/acmesh-official/acme.sh@master/acme.sh'; do
        log "下载官方 acme.sh 主程序：$url"
        rm -f "$core"
        if curl -fLsS --retry 2 --connect-timeout 10 --max-time 180 "$url" -o "$core"; then
            if [[ -s "$core" ]] &&
               (( $(wc -c < "$core") >= 100000 )) &&
               [[ "$(head -n 1 "$core")" == '#!/usr/bin/env sh' ]] &&
               grep -Eq '^VER=[0-9]+\.[0-9]+\.[0-9]+' "$core" &&
               sh -n "$core"; then
                downloaded=1
                break
            fi
            bytes="$(wc -c < "$core" 2>/dev/null || echo 0)"
            first_line="$(head -n 1 "$core" 2>/dev/null | cut -c1-160 || true)"
            warn "下载内容校验失败（${bytes} bytes，首行：${first_line:-<empty>}），尝试备用源。"
        else
            warn '官方 acme.sh 主程序下载失败，尝试备用源。'
        fi
    done
    (( downloaded == 1 )) || die '无法下载有效的 acme.sh 官方主程序；请检查 VPS 到 raw.githubusercontent.com / cdn.jsdelivr.net 的 HTTPS 连接。'

    source_version="$(sed -n 's/^VER=//p' "$core" | head -n 1)"
    log "已验证 acme.sh 主程序版本：$source_version"

    # acme.sh's --install copies optional plugin directories when present.
    # This installer only uses --webroot (HTTP-01), so empty directories are
    # sufficient and no DNS/deploy/notification plugins are required.
    install -d -m 0700 "$source_dir/dnsapi" "$source_dir/deploy" "$source_dir/notify"
    install -m 0700 "$core" "$source_dir/acme.sh"

    local -a install_args
    install_args=(--install --home "$ACME_HOME" --no-profile)
    [[ -z "$EMAIL" ]] || install_args+=(-m "$EMAIL")
    log '从已验证的本地 acme.sh 主程序安装，并配置自动续期 cron。'
    (
        cd "$source_dir"
        ./acme.sh "${install_args[@]}"
    ) || die 'acme.sh 本地安装失败。'

    [[ -x "$ACME_BIN" ]] || die 'acme.sh 安装完成后未找到可执行文件。'
    "$ACME_BIN" --version
}

issue_certificate() {
    log "检查 Let's Encrypt ECDSA P-384 证书：$DOMAIN"
    if [[ ! -x "$ACME_BIN" ]]; then
        install_acme_sh
    fi
    [[ -x "$ACME_BIN" ]] || die 'acme.sh 安装失败。'
    "$ACME_BIN" --set-default-ca --server letsencrypt

    local cert="$ACME_HOME/${DOMAIN}_ecc/fullchain.cer" key="$ACME_HOME/${DOMAIN}_ecc/${DOMAIN}.key"
    if [[ -s "$cert" && -s "$key" ]] && openssl x509 -in "$cert" -noout -checkhost "$DOMAIN" >/dev/null 2>&1 && openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1; then
        log '已有证书仍有效，不强制续期；直接部署现有证书。'
    elif [[ -s "$cert" && -s "$key" ]]; then
        warn '现有证书无效或过期，尝试强制续期。'
        "$ACME_BIN" --renew -d "$DOMAIN" --ecc --force || die '已有证书续期失败。'
    else
        "$ACME_BIN" --issue --server letsencrypt --webroot "$NGINX_ROOT" -d "$DOMAIN" --keylength ec-384 || die '证书申请失败。'
    fi
    [[ -s "$cert" && -s "$key" ]] || die 'acme.sh 证书或私钥缺失。'
    openssl x509 -in "$cert" -noout -checkhost "$DOMAIN" >/dev/null || die '证书域名不匹配。'
    openssl x509 -in "$cert" -noout -checkend 0 >/dev/null || die '证书已过期。'
    local cp kp
    cp="$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
    kp="$(openssl pkey -in "$key" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
    [[ -n "$cp" && "$cp" == "$kp" ]] || die '证书与私钥不匹配。'

    install -d -m 0700 "$NGINX_SSL_ROOT"
    "$ACME_BIN" --install-cert --ecc -d "$DOMAIN" \
        --key-file "$NGINX_SSL_ROOT/${DOMAIN}.key" \
        --fullchain-file "$NGINX_SSL_ROOT/${DOMAIN}.fullchain.pem" \
        --reloadcmd 'systemctl reload nginx.service'
    chmod 600 "$NGINX_SSL_ROOT/${DOMAIN}.key"
    chmod 644 "$NGINX_SSL_ROOT/${DOMAIN}.fullchain.pem"
    openssl x509 -in "$NGINX_SSL_ROOT/${DOMAIN}.fullchain.pem" -noout -checkhost "$DOMAIN" >/dev/null || die '部署后的证书域名不匹配。'
}

configure_nginx_tls() {
    [[ -s "$NGINX_ROOT/index.html" ]] || cat > "$NGINX_ROOT/index.html" <<'HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>DevNotes - Cloud & Network Engineering</title>
<style>
body{font-family:system-ui,-apple-system,sans-serif;max-width:760px;margin:40px auto;padding:0 20px;line-height:1.6;color:#222;background:#fafafa}
header{border-bottom:1px solid #e5e5e5;padding-bottom:16px;margin-bottom:32px}
nav a{margin-right:16px;color:#0066cc;text-decoration:none;font-size:14px}
article{background:#fff;padding:24px;border-radius:8px;border:1px solid #eaeaea;margin-bottom:20px}
footer{margin-top:48px;font-size:13px;color:#666;text-align:center}
</style>
</head>
<body>
<header><h1>DevNotes</h1><nav><a href="#arch">Architecture</a><a href="#linux">Linux Kernel</a><a href="#about">About</a></nav></header>
<main>
<article id="arch"><h2>Optimizing TCP Congestion Control on Linux</h2><p>Modern high-bandwidth, long-distance links benefit from well-tuned network stacks and fair queuing.</p></article>
<article id="linux"><h2>TLS 1.3 Handshake & Forward Secrecy</h2><p>Modern TLS deployments balance interoperability, performance and cryptographic security across edge nodes.</p></article>
</main>
<footer>&copy; 2026 DevNotes Engineering. All rights reserved.</footer>
</body>
</html>
HTML
    cat > "$NGINX_TLS_CONF" <<EOF
# Managed by vless-reality-auto-install.sh
server {
    listen 127.0.0.1:8443 ssl default_server;
    server_name _;
    ssl_reject_handshake on;
}
server {
    listen 127.0.0.1:8443 ssl;
    server_name ${DOMAIN};
    ssl_certificate ${NGINX_SSL_ROOT}/${DOMAIN}.fullchain.pem;
    ssl_certificate_key ${NGINX_SSL_ROOT}/${DOMAIN}.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ecdh_curve secp384r1;
    ssl_session_cache shared:VlessRealityTLS:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;
    root ${NGINX_ROOT};
    index index.html;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
    nginx -t || die 'Nginx TLS 配置测试失败。'
    systemctl reload nginx.service
    curl -kfsS --resolve "${DOMAIN}:8443:127.0.0.1" "https://${DOMAIN}:8443/" >/dev/null || die '本机 Nginx TLS 测试失败。'
}

prepare_existing_xray_binary() {
    # The upstream installer calls xray -version before installing anything.
    [[ -e "$XRAY_BIN" || -L "$XRAY_BIN" ]] || return 0
    [[ -f "$XRAY_BIN" && ! -L "$XRAY_BIN" ]] || die "现有 Xray 路径不是普通文件：$XRAY_BIN；请先检查。"

    local mount_opts
    if command -v findmnt >/dev/null 2>&1; then
        mount_opts="$(findmnt -n -o OPTIONS -T "$XRAY_BIN" 2>/dev/null || true)"
        case ",$mount_opts," in
            *,noexec,*) die "/usr/local/bin 所在文件系统带 noexec，不能执行 Xray。请先修复挂载选项；脚本不会绕过 noexec。" ;;
        esac
    fi
    if [[ ! -x "$XRAY_BIN" ]]; then
        warn "发现现有 Xray 没有执行权限（$(stat -c '%A %a' "$XRAY_BIN" 2>/dev/null || echo unknown)），修复为 0755。"
        chmod 0755 "$XRAY_BIN" || die "无法为 $XRAY_BIN 设置执行权限。"
    fi
    if "$XRAY_BIN" -version >/dev/null 2>&1; then
        log '现有 Xray 二进制可执行，继续交给官方安装器检查版本。'
        return 0
    fi
    warn '现有 Xray 二进制仍无法运行；先将旧文件备份到临时目录，再由官方安装器重新安装。'
    cp -a "$XRAY_BIN" "$BACKUP_DIR/xray.unusable"
    mv -f "$XRAY_BIN" "$TMP_DIR/xray.unusable"
}

install_xray() {
    local installer="$TMP_DIR/install-release.sh" version
    log '下载并运行 XTLS 官方安装器。'
    curl -fL --retry 3 --connect-timeout 10 "$XRAY_INSTALLER_URL" -o "$installer"
    chmod 0700 "$installer"
    prepare_existing_xray_binary

    local -a args=(install --without-geodata --manually-restart-later)
    [[ -f /etc/systemd/system/xray.service ]] && args+=(--no-update-service)
    XRAY_CHANGED=1
    bash "$installer" "${args[@]}"

    [[ -f "$XRAY_BIN" ]] || die '官方安装器完成后没有生成 Xray 二进制。'
    chmod 0755 "$XRAY_BIN"
    [[ -x "$XRAY_BIN" ]] || die 'Xray 二进制没有执行权限。'
    "$XRAY_BIN" -version >/dev/null 2>&1 || die '官方安装器安装后的 Xray 仍无法执行；请检查架构、挂载 noexec 或文件完整性。'

    systemctl stop xray.service >/dev/null 2>&1 || true
    version="$(xray_version_line)" || die '无法读取 Xray 版本信息。'
    log "当前版本：$version"
    version_at_least "$version" "$XRAY_MIN_VERSION" || die "Xray 版本低于要求 $XRAY_MIN_VERSION。"

    bash "$installer" update-geodata
    [[ -s "$XRAY_DATA/geoip.dat" && -s "$XRAY_DATA/geosite.dat" ]] || die 'GeoIP/GeoSite 数据文件不完整。'
}

load_state() {
    if [[ -s "$STATE_FILE" ]]; then
        python3 - "$STATE_FILE" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
for k in ('privateKey','publicKey','shortId','clients'):
    if k not in s:
        raise SystemExit('state.json 缺少字段：'+k)
if not isinstance(s['clients'],list):
    raise SystemExit('clients 格式错误')
PY
        chmod 600 "$STATE_FILE"
    else
        if [[ -s "$XRAY_CONFIG" ]] && python3 - "$XRAY_CONFIG" "$TAG4" "$TAG6" "$LEGACY_TAG" <<'PY'
import json,sys
c=json.load(open(sys.argv[1])); tags=set(sys.argv[2:])
raise SystemExit(0 if any(isinstance(x,dict) and x.get('tag') in tags for x in c.get('inbounds',[])) else 1)
PY
        then
            die '发现已有受管或旧版入站，但 state.json 不存在；为防止更换节点身份，停止。'
        fi
        "$XRAY_BIN" x25519 > "$TMP_DIR/x25519.txt" 2>&1 || { cat "$TMP_DIR/x25519.txt" >&2; die 'xray x25519 失败。'; }
        python3 - "$TMP_DIR/x25519.txt" "$STATE_FILE" <<'PY'
import json,re,secrets,sys
text=open(sys.argv[1],encoding='utf-8',errors='replace').read(); v={}
for line in text.splitlines():
    m=re.match(r'\s*([^:]+):\s*(\S+)\s*$',line)
    if not m:
        continue
    k=re.sub(r'[^a-z]','',m.group(1).lower()); value=m.group(2)
    if k in ('privatekey','private'):
        v['privateKey']=value
    if k in ('password','passwordpublickey','publickey','public'):
        v['publicKey']=value
if not v.get('privateKey') or not v.get('publicKey'):
    raise SystemExit('无法解析 Xray x25519 密钥输出')
v.update(shortId=secrets.token_hex(8),clients=[])
with open(sys.argv[2],'w') as f:
    json.dump(v,f,indent=2); f.write('\n')
PY
        chmod 600 "$STATE_FILE"
    fi
}

reconcile_clients() {
    [[ -s "$XRAY_CONFIG" ]] || return 0
    python3 - "$XRAY_CONFIG" "$STATE_FILE" "$TAG4" "$TAG6" <<'PY'
import json,sys
cfg=json.load(open(sys.argv[1])); path=sys.argv[2]; tags=set(sys.argv[3:]); s=json.load(open(path))
ids={x.get('id') for x in s['clients'] if isinstance(x,dict)}
for inbound in cfg.get('inbounds',[]):
    if not isinstance(inbound,dict) or inbound.get('tag') not in tags:
        continue
    reality=inbound.get('streamSettings',{}).get('realitySettings',{})
    if reality.get('privateKey') and reality['privateKey']!=s['privateKey']:
        raise SystemExit('受管入站私钥与 state.json 不一致，停止。')
    if reality.get('shortIds') and s['shortId'] not in reality['shortIds']:
        raise SystemExit('受管入站 ShortID 与 state.json 不一致，停止。')
    for c in inbound.get('settings',{}).get('clients',[]):
        uid=c.get('id') if isinstance(c,dict) else None
        if uid and uid not in ids:
            email=c.get('email',f'imported-{len(s["clients"])+1}@vless.local')
            s['clients'].append({'id':uid,'email':email,'remark':email}); ids.add(uid)
with open(path,'w') as f:
    json.dump(s,f,indent=2,ensure_ascii=False); f.write('\n')
PY
    chmod 600 "$STATE_FILE"
}

collect_clients() {
    local current count prefix
    current="$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["clients"]))' "$STATE_FILE")"
    (( current > 0 )) || current=1
    count="$(ask '客户端 UUID 总数（已有账号保留，不自动删除）' "$current")"
    [[ "$count" =~ ^[0-9]+$ ]] && (( 10#$count >= 1 && 10#$count <= 100 )) || die '客户端数量必须为 1–100。'
    prefix="$(ask '新客户端备注前缀' 'VPS')"
    prefix="$(printf '%s' "$prefix" | tr -cd 'A-Za-z0-9_-')"
    [[ -n "$prefix" ]] || die '备注前缀不能为空。'
    python3 - "$STATE_FILE" "$count" "$prefix" <<'PY'
import json,sys,uuid
p,n,prefix=sys.argv[1],int(sys.argv[2]),sys.argv[3]; s=json.load(open(p)); c=s['clients']
while len(c)<n:
    i=len(c)+1; name=f'{prefix}-{i:02d}'
    c.append({'id':str(uuid.uuid4()),'email':name+'@vless.local','remark':name})
with open(p,'w') as f:
    json.dump(s,f,indent=2,ensure_ascii=False); f.write('\n')
PY
    chmod 600 "$STATE_FILE"
}

build_config() {
    local out="$TMP_DIR/config.json"
    python3 - "$XRAY_CONFIG" "$out" "$STATE_FILE" "$FAMILY" "$EGRESS_FAMILY" "$DOMAIN" "$TAG4" "$TAG6" "$EGRESS_TAG" <<'PY'
import copy,json,os,sys
src,out,state_path,fam,egress_family,domain,tag4,tag6,egress_tag=sys.argv[1:]
cfg=json.load(open(src)) if os.path.exists(src) else {}
if not isinstance(cfg,dict):
    raise SystemExit('Xray 配置根节点不是对象')
for key in ('inbounds','outbounds'):
    cfg.setdefault(key,[])
    if not isinstance(cfg[key],list):
        raise SystemExit(key+' 不是数组')
s=json.load(open(state_path)); tags={tag4,tag6}; active=tag6 if fam=='2' else tag4
for i in cfg['inbounds']:
    if isinstance(i,dict) and i.get('tag') in tags:
        if i.get('protocol')!='vless' or i.get('streamSettings',{}).get('security')!='reality':
            raise SystemExit('受管 tag 已存在但协议不是 VLESS REALITY')
clients=[]
for c in s['clients']:
    if not isinstance(c,dict) or not c.get('id'):
        raise SystemExit('客户端 state 记录无效')
    clients.append({'id':c['id'],'flow':'xtls-rprx-vision','email':c.get('email',c.get('remark','client'))})
listen='::' if fam in ('2','3') else '0.0.0.0'
# Mihomo currently reports REALITY client version 1.8.2. Set this explicit
# floor for compatibility; the independent X25519MLKEM768 key-share requirement
# is handled by the client's support-x25519mlkem768 option / compatible TLS stack.
stream={'network':'raw','security':'reality','realitySettings':{'show':False,'target':'127.0.0.1:8443','xver':0,'serverNames':[domain],'privateKey':s['privateKey'],'shortIds':[s['shortId']],'minClientVer':'1.8.2'}}
if fam=='2':
    stream['sockopt']={'v6only':True}
elif fam=='3':
    stream['sockopt']={'v6only':False}
new={'tag':active,'listen':listen,'port':443,'protocol':'vless','settings':{'clients':clients,'decryption':'none'},'streamSettings':stream,'sniffing':{'enabled':True,'destOverride':['http','tls','quic'],'routeOnly':True}}
# Preserve unrelated inbounds; replace this project's listener and remove its stale family tag.
cfg['inbounds']=[i for i in cfg['inbounds'] if not (isinstance(i,dict) and i.get('tag') in tags)]
cfg['inbounds'].append(new)
# Keep an existing normal outbound. Add direct only if no usable non-block outbound exists.
other=[o for o in cfg['outbounds'] if isinstance(o,dict) and o.get('tag') not in ('block-cn',egress_tag)]
if not other:
    cfg['outbounds'].insert(0,{'tag':'direct','protocol':'freedom','settings':{}})
# Validate reserved tags before replacing the script-managed entries.
blocks=[o for o in cfg['outbounds'] if isinstance(o,dict) and o.get('tag')=='block-cn']
if len(blocks)>1:
    raise SystemExit('存在多个 block-cn outbound，拒绝自动合并')
if blocks and blocks[0].get('protocol')!='blackhole':
    raise SystemExit('现有 block-cn 不是 blackhole，拒绝覆盖')
existing=[o for o in cfg['outbounds'] if isinstance(o,dict) and o.get('tag')==egress_tag]
if len(existing)>1:
    raise SystemExit('存在多个 '+egress_tag+' outbound，拒绝自动合并')
strategy='ForceIPv4' if egress_family=='4' else 'ForceIPv6'
managed_egress={'tag':egress_tag,'protocol':'freedom','settings':{},'streamSettings':{'sockopt':{'domainStrategy':strategy}}}
if existing:
    old=existing[0]
    old_stream=old.get('streamSettings')
    old_sock=old_stream.get('sockopt',{}) if isinstance(old_stream,dict) else None
    if (old.get('protocol')!='freedom' or old.get('settings',{})!={} or
        set(old.keys())!={'tag','protocol','settings','streamSettings'} or
        not isinstance(old_stream,dict) or set(old_stream.keys())!={'sockopt'} or
        not isinstance(old_sock,dict) or set(old_sock.keys())!={'domainStrategy'} or
        old_sock.get('domainStrategy') not in ('ForceIPv4','ForceIPv6')):
        raise SystemExit('保留的专用出站 tag 已存在但不符合本脚本旧版格式，拒绝覆盖：'+egress_tag)
cfg['outbounds']=[o for o in cfg['outbounds'] if not (isinstance(o,dict) and o.get('tag') in ('block-cn',egress_tag))]
cfg['outbounds'].append({'tag':'block-cn','protocol':'blackhole','settings':{}})
cfg['outbounds'].append(managed_egress)
r=cfg.setdefault('routing',{})
if not isinstance(r,dict) or r.get('script'):
    raise SystemExit('现有 routing 无法安全合并')
r['domainStrategy']='IPOnDemand'; rules=r.setdefault('rules',[])
if not isinstance(rules,list):
    raise SystemExit('routing.rules 不是数组')
def inbound_tags(x):
    t=x.get('inboundTag',[]) if isinstance(x,dict) else []
    return [t] if isinstance(t,str) else t if isinstance(t,list) else []
def ours_cn(x):
    if not isinstance(x,dict) or x.get('type')!='field' or x.get('outboundTag')!='block-cn':
        return False
    t=inbound_tags(x)
    if len(t)!=1 or t[0] not in tags:
        return False
    if set(x.keys())=={'type','inboundTag','domain','outboundTag'}:
        return x.get('domain')==['geosite:cn']
    if set(x.keys())=={'type','inboundTag','ip','outboundTag'}:
        return x.get('ip')==['geoip:cn']
    return False
def ours_egress(x):
    return (isinstance(x,dict) and set(x.keys())=={'type','inboundTag','outboundTag'} and
            x.get('type')=='field' and x.get('outboundTag')==egress_tag and
            len(inbound_tags(x))==1 and inbound_tags(x)[0] in tags)
r['rules']=[x for x in rules if not (ours_cn(x) or ours_egress(x))]
r['rules']=[
    {'type':'field','inboundTag':[active],'domain':['geosite:cn'],'outboundTag':'block-cn'},
    {'type':'field','inboundTag':[active],'ip':['geoip:cn'],'outboundTag':'block-cn'},
    {'type':'field','inboundTag':[active],'outboundTag':egress_tag}
]+r['rules']
s['minClientVer']='1.8.2'
s['egressFamily']=egress_family
s['egressStrategy']=strategy
with open(out,'w') as f:
    json.dump(cfg,f,indent=2,ensure_ascii=False); f.write('\n')
with open(state_path,'w') as f:
    json.dump(s,f,indent=2,ensure_ascii=False); f.write('\n')
print('minClientVer=1.8.2 (Mihomo compatibility)'); print('activeTag='+active); print('egressStrategy='+strategy)
PY
    ACTIVE_TAG="$TAG4"
    [[ "$FAMILY" == 2 ]] && ACTIVE_TAG="$TAG6"
    XRAY_CONFIG_TMP="$out"
}

install_firewall() {
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        die 'UFW 正在运行；为避免冲突，请先统一防火墙管理方式。'
    fi
    if systemctl is-active --quiet firewalld.service 2>/dev/null; then
        die 'firewalld 正在运行；为避免冲突，请先统一防火墙管理方式。'
    fi
    printf '%s\n' "$SSH_PORT" > "$STATE_DIR/ssh-port"
    printf '%s\n' "$FAMILY" > "$STATE_DIR/firewall-family"
    chmod 600 "$STATE_DIR/ssh-port" "$STATE_DIR/firewall-family"

    cat > "$FW_SCRIPT" <<'FW'
#!/usr/bin/env bash
set -Eeuo pipefail
STATE=/root/vless-reality
PORT="$(cat "$STATE/ssh-port")"
FAMILY="$(cat "$STATE/firewall-family")"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1 && PORT <= 65535 )) || exit 1
[[ "$FAMILY" == 1 || "$FAMILY" == 2 || "$FAMILY" == 3 ]] || exit 1
CHAIN='VLESS_REALITY_IN'
OWNED_RE='vless-reality-managed-(v1|chain-v2|chain-v3|v2-v4|v2-v6)'

chain_exists() { "$1" -S "$CHAIN" >/dev/null 2>&1; }
chain_owned() {
    "$1" -S "$CHAIN" 2>/dev/null | grep -Eq -- "$OWNED_RE"
}
remove_owned_chain() {
    local bin="$1"
    command -v "$bin" >/dev/null 2>&1 || return 0
    "$bin" -S INPUT >/dev/null 2>&1 || return 0
    chain_exists "$bin" || return 0
    chain_owned "$bin" || { echo "Refusing to remove unowned $CHAIN in $bin" >&2; return 1; }
    while "$bin" -C INPUT -j "$CHAIN" 2>/dev/null; do
        "$bin" -D INPUT -j "$CHAIN"
    done
    "$bin" -F "$CHAIN"
    "$bin" -X "$CHAIN"
}
apply_chain() {
    local bin="$1" marker="$2" kind="$3" icmp_type
    command -v "$bin" >/dev/null 2>&1 || { echo "Required firewall command not found: $bin" >&2; return 1; }
    "$bin" -S INPUT >/dev/null 2>&1 || { echo "Cannot inspect INPUT chain for $bin" >&2; return 1; }
    if chain_exists "$bin"; then
        chain_owned "$bin" || { echo "Refusing to flush unowned $CHAIN in $bin" >&2; return 1; }
        "$bin" -F "$CHAIN"
    else
        "$bin" -N "$CHAIN"
    fi

    "$bin" -A "$CHAIN" -p tcp --dport "$PORT" -j ACCEPT
    "$bin" -A "$CHAIN" -p tcp --dport 80 -j ACCEPT
    "$bin" -A "$CHAIN" -p tcp --dport 443 -j ACCEPT
    if [[ "$kind" == ipv4 ]]; then
        "$bin" -A "$CHAIN" -p icmp --icmp-type echo-request -j DROP
    else
        # Preserve essential ICMPv6 diagnostics and neighbor/router discovery.
        for icmp_type in destination-unreachable packet-too-big time-exceeded parameter-problem router-solicitation router-advertisement neighbour-solicitation neighbour-advertisement; do
            "$bin" -A "$CHAIN" -p ipv6-icmp --icmpv6-type "$icmp_type" -j ACCEPT
        done
        # Keep the previous no-ping behavior without blocking required ICMPv6.
        "$bin" -A "$CHAIN" -p ipv6-icmp --icmpv6-type echo-request -j DROP
    fi
    "$bin" -A "$CHAIN" -m comment --comment "$marker" -j RETURN

    # Reinsert the managed jump at the beginning so the rules are deterministic.
    while "$bin" -C INPUT -j "$CHAIN" 2>/dev/null; do
        "$bin" -D INPUT -j "$CHAIN"
    done
    "$bin" -I INPUT 1 -j "$CHAIN"
}

case "$FAMILY" in
    1)
        apply_chain iptables vless-reality-managed-v2-v4 ipv4
        # Remove only a chain carrying this script's marker from an older dual-stack install.
        remove_owned_chain ip6tables
        ;;
    2)
        remove_owned_chain iptables
        apply_chain ip6tables vless-reality-managed-v2-v6 ipv6
        ;;
    3)
        apply_chain iptables vless-reality-managed-v2-v4 ipv4
        apply_chain ip6tables vless-reality-managed-v2-v6 ipv6
        ;;
esac
FW
    chmod 700 "$FW_SCRIPT"
    cat > "$FW_UNIT" <<EOF
[Unit]
Description=VLESS REALITY input firewall rules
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

install_updater() {
    cat > "$UPDATE_SCRIPT" <<'UPD'
#!/usr/bin/env bash
set -Eeuo pipefail
BIN=/usr/local/bin/xray
CONF=/usr/local/etc/xray/config.json
DATA=/usr/local/share/xray
URL=https://github.com/XTLS/Xray-install/raw/main/install-release.sh
ROOT=/root/vless-reality/backups
MIN=26.9.9
mkdir -p "$ROOT"
B="$(mktemp -d "$ROOT/update-$(date +%Y%m%d-%H%M%S).XXXXXX")"
T="$(mktemp -d)"
cleanup(){ rm -rf "$T"; }; trap cleanup EXIT
WAS=0; systemctl is-active --quiet xray.service && WAS=1 || true
cp -a "$BIN" "$B/xray.before"
[[ -d "$DATA" ]] && cp -a "$DATA" "$B/data.before"
rollback(){
    echo '[WARN] Xray 更新失败，正在回滚。' >&2
    systemctl stop xray.service >/dev/null 2>&1 || true
    cp -a "$B/xray.before" "$BIN"
    chmod 0755 "$BIN"
    if [[ -d "$B/data.before" ]]; then rm -rf "$DATA"; cp -a "$B/data.before" "$DATA"; fi
    if (( WAS )); then systemctl start xray.service >/dev/null 2>&1 || true; fi
}
curl -fsSL --retry 3 "$URL" -o "$T/install-release.sh"
chmod 700 "$T/install-release.sh"
# Repair the executable before the upstream installer invokes xray -version.
if command -v findmnt >/dev/null 2>&1; then
    OPTS="$(findmnt -n -o OPTIONS -T "$BIN" 2>/dev/null || true)"
    case ",$OPTS," in *,noexec,*) echo 'Xray path is on a noexec filesystem.' >&2; exit 1;; esac
fi
chmod 0755 "$BIN"
if ! "$BIN" -version >/dev/null 2>&1; then
    mv "$BIN" "$T/xray.unusable"
fi
if ! bash "$T/install-release.sh" install --without-geodata --manually-restart-later --no-update-service; then rollback; exit 1; fi
chmod 0755 "$BIN"
if ! "$BIN" -version >/dev/null 2>&1; then rollback; exit 1; fi
if ! bash "$T/install-release.sh" update-geodata; then rollback; exit 1; fi
VERSION_OUTPUT="$("$BIN" version 2>&1)" || { rollback; exit 1; }
V="${VERSION_OUTPUT%%$'\n'*}"
python3 - "$V" "$MIN" <<'PY' || { rollback; exit 1; }
import re,sys
def p(s):
    m=re.search(r'(\d+)\.(\d+)\.(\d+)',s)
    if not m: raise SystemExit(1)
    return tuple(map(int,m.groups()))
raise SystemExit(0 if p(sys.argv[1])>=p(sys.argv[2]) else 1)
PY
[[ -s "$DATA/geoip.dat" && -s "$DATA/geosite.dat" ]] || { rollback; exit 1; }
"$BIN" run -test -config "$CONF" || { rollback; exit 1; }
if (( WAS )); then systemctl restart xray.service && systemctl is-active --quiet xray.service || { rollback; exit 1; }; fi
echo "Xray updated successfully: $V"
echo "Backup: $B"
UPD
    chmod 700 "$UPDATE_SCRIPT"
    cat > "$UPDATE_UNIT" <<EOF
[Unit]
Description=Weekly Xray and Geo data update
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=${UPDATE_SCRIPT}
EOF
    cat > "$UPDATE_TIMER" <<'EOF'
[Unit]
Description=Weekly Xray update timer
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

generate_qr() {
    log '生成客户端分享链接、二维码、Xray JSON、Mihomo YAML 和参数说明。'
    python3 - "$STATE_FILE" "$SHARE_DIR" "$DOMAIN" "$VLESS_PORT" "$XRAY_CONFIG" <<'PY'
import json, os, re, sys, urllib.parse

state_path, out, host, port, config_path = sys.argv[1:]
os.makedirs(out, mode=0o700, exist_ok=True)
os.chmod(out, 0o700)

with open(state_path, encoding='utf-8') as f:
    state = json.load(f)
with open(config_path, encoding='utf-8') as f:
    server_config = json.load(f)

clients = state.get('clients', [])
if not clients:
    raise SystemExit('没有客户端 UUID，不能生成客户端配置。')

managed_tags = {'vless-reality-v4-in', 'vless-reality-v6-in'}
managed = [
    item for item in server_config.get('inbounds', [])
    if isinstance(item, dict)
    and item.get('tag') in managed_tags
    and item.get('protocol') == 'vless'
    and int(item.get('port', 0)) == int(port)
]
if len(managed) != 1:
    raise SystemExit('无法唯一定位本项目受管 VLESS 入站，拒绝生成客户端文件。')

inbound = managed[0]
stream = inbound.get('streamSettings', {})
reality = stream.get('realitySettings', {})
if stream.get('security') != 'reality' or not reality:
    raise SystemExit('受管入站不是 REALITY 配置，拒绝生成客户端文件。')
if host not in reality.get('serverNames', []):
    raise SystemExit('输入域名与服务端 REALITY serverNames 不一致。')

public_key = state.get('publicKey')
short_id = state.get('shortId')
if not public_key or not short_id:
    raise SystemExit('state.json 缺少 REALITY 公钥或 Short ID。')

min_client_ver = reality.get('minClientVer') or '未设置'
egress_family = state.get('egressFamily', '?')

# Only remove files owned by this exporter. Leave unrelated files untouched.
owned = re.compile(r'client-\d{2}(?:\.txt|\.png|-xray\.json|-mihomo\.yaml|-details\.txt)$')
for filename in os.listdir(out):
    if owned.fullmatch(filename):
        target = os.path.join(out, filename)
        if os.path.isfile(target):
            os.remove(target)

def q(value):
    # JSON double-quoted strings are valid YAML double-quoted scalars.
    return json.dumps(str(value), ensure_ascii=False)

summary = [
    'VLESS + Vision + REALITY 客户端配置',
    f'服务器地址：{host}:{port}',
    f'REALITY SNI：{host}',
    '协议：VLESS',
    '传输：TCP / RAW（客户端软件按各自格式填写）',
    '安全层：REALITY',
    'Flow：xtls-rprx-vision',
    'TLS Fingerprint：chrome',
    f'服务端 minClientVer：{min_client_ver}',
    f'服务端出站地址族：IPv{egress_family}',
    '',
    '每个客户端文件：',
    '  .txt             通用 vless:// 分享链接（小火箭等扫码/粘贴导入）',
    '  .png             对应二维码',
    '  -xray.json       Xray 客户端完整配置（本机 SOCKS 10808 / HTTP 10809）',
    '  -mihomo.yaml     Mihomo 独立最小配置文件',
    '  -details.txt     中文逐项参数说明',
    '',
    '安全提示：客户端文件含 UUID，按密码类资料保管；不要公开上传。',
    '兼容提示：Mihomo 官方文档不保证与 Xray-core 26.7.11+ REALITY 服务端兼容。',
    'Mihomo YAML 是按现行配置字段导出的模板；文件格式正确不代表该 Xray 版本一定能完成握手。',
    ''
]

for index, client in enumerate(clients, 1):
    if not isinstance(client, dict) or not client.get('id'):
        raise SystemExit(f'第 {index} 个客户端记录缺少 UUID。')

    uid = str(client['id'])
    remark = str(client.get('remark') or client.get('email') or f'Client-{index:02d}')
    basename = f'client-{index:02d}'

    query = urllib.parse.urlencode([
        ('encryption', 'none'),
        ('flow', 'xtls-rprx-vision'),
        ('security', 'reality'),
        ('sni', host),
        ('fp', 'chrome'),
        ('support-x25519mlkem768', 'true'),
        ('pbk', public_key),
        ('sid', short_id),
        ('type', 'tcp')
    ])
    uri = f'vless://{uid}@{host}:{port}?{query}#{urllib.parse.quote(remark, safe="")}'

    with open(os.path.join(out, basename + '.txt'), 'w', encoding='utf-8') as f:
        f.write(uri + '\n')

    # A standalone Xray client profile with local SOCKS5 and HTTP inbound ports.
    xray_client = {
        'log': {'loglevel': 'warning'},
        'inbounds': [
            {
                'tag': 'socks-in',
                'listen': '127.0.0.1',
                'port': 10808,
                'protocol': 'socks',
                'settings': {'auth': 'noauth', 'udp': True, 'userLevel': 0},
                'sniffing': {
                    'enabled': True,
                    'destOverride': ['http', 'tls', 'quic'],
                    'routeOnly': True
                }
            },
            {
                'tag': 'http-in',
                'listen': '127.0.0.1',
                'port': 10809,
                'protocol': 'http',
                'settings': {}
            }
        ],
        'outbounds': [
            {
                'tag': 'proxy',
                'protocol': 'vless',
                'settings': {
                    'vnext': [{
                        'address': host,
                        'port': int(port),
                        'users': [{
                            'id': uid,
                            'encryption': 'none',
                            'flow': 'xtls-rprx-vision'
                        }]
                    }]
                },
                'streamSettings': {
                    'network': 'raw',
                    'security': 'reality',
                    'realitySettings': {
                        'serverName': host,
                        'fingerprint': 'chrome',
                        'password': public_key,
                        'shortId': short_id
                    }
                }
            }
        ],
        'routing': {
            'domainStrategy': 'AsIs',
            'rules': [{
                'type': 'field',
                'inboundTag': ['socks-in', 'http-in'],
                'outboundTag': 'proxy'
            }]
        }
    }
    xray_path = os.path.join(out, basename + '-xray.json')
    with open(xray_path, 'w', encoding='utf-8') as f:
        json.dump(xray_client, f, indent=2, ensure_ascii=False)
        f.write('\n')

    # Mihomo profile. Upstream currently does not promise compatibility with Xray 26.7.11+.
    mihomo_lines = [
        '# Mihomo minimal profile generated by vless-reality-auto-install',
        '# Compatibility note: current Mihomo docs do not guarantee Xray-core 26.7.11+ REALITY compatibility.',
        'mixed-port: 7890',
        'allow-lan: false',
        'mode: rule',
        'log-level: warning',
        'proxies:',
        f'  - name: {q(remark)}',
        '    type: vless',
        f'    server: {q(host)}',
        f'    port: {int(port)}',
        f'    uuid: {q(uid)}',
        '    encryption: none',
        '    flow: xtls-rprx-vision',
        '    network: tcp',
        '    udp: true',
        '    tls: true',
        f'    servername: {q(host)}',
        '    client-fingerprint: chrome',
        '    reality-opts:',
        f'      public-key: {q(public_key)}',
        f'      short-id: {q(short_id)}',
        '      support-x25519mlkem768: true',
        'proxy-groups:',
        '  - name: PROXY',
        '    type: select',
        f'    proxies: [{q(remark)}]',
        'rules:',
        '  - MATCH,PROXY',
        ''
    ]
    mihomo_path = os.path.join(out, basename + '-mihomo.yaml')
    with open(mihomo_path, 'w', encoding='utf-8') as f:
        f.write('\n'.join(mihomo_lines))

    details = [
        f'客户端：{remark}',
        f'服务器地址：{host}',
        f'服务器端口：{port}',
        f'UUID：{uid}',
        '协议：VLESS',
        '加密：none',
        'Flow：xtls-rprx-vision',
        '传输方式：TCP（Xray 配置内部使用 RAW）',
        '安全层：REALITY',
        f'SNI / serverName：{host}',
        'TLS Fingerprint：chrome',
        f'REALITY Public Key：{public_key}',
        f'REALITY Short ID：{short_id}',
        f'服务端 minClientVer：{min_client_ver}',
        '分享链接扩展参数 support-x25519mlkem768：true',
        '',
        '文件用途：',
        f'  {basename}.txt：小火箭、V2RayN 等支持 VLESS REALITY 的客户端可扫码或粘贴导入。',
        f'  {basename}.png：对应二维码。',
        f'  {basename}-xray.json：Xray 客户端完整配置；本机 SOCKS5 监听 127.0.0.1:10808，HTTP 监听 127.0.0.1:10809。',
        f'  {basename}-mihomo.yaml：Mihomo 最小配置文件，可作为独立配置导入；如合并到已有配置，只复制 proxies 下的节点条目，并自行加入代理组。',
        '',
        '重要兼容说明：',
        'Mihomo 官方文档目前明确提示，不保证与 Xray-core 26.7.11 及以上版本的 REALITY 服务端兼容。',
        '本服务器脚本的 Xray 最低版本为 26.9.9；minClientVer=1.8.2 不能绕过上述握手兼容问题。',
        '因此 Mihomo YAML 仅作为配置导出，不代表当前 Mihomo 一定可以连接此 Xray 服务端。',
        'Xray JSON 使用当前 Xray REALITY 客户端字段 password 存放服务端公钥；它不是服务端私钥。',
        '',
        '保密：此文件包含 UUID。请勿放入公开仓库或发给不可信的人。'
    ]
    details_path = os.path.join(out, basename + '-details.txt')
    with open(details_path, 'w', encoding='utf-8') as f:
        f.write('\n'.join(details) + '\n')

    summary += [
        f'{basename}（{remark}）',
        f'  分享链接：{basename}.txt',
        f'  二维码：{basename}.png',
        f'  Xray：{basename}-xray.json',
        f'  Mihomo：{basename}-mihomo.yaml',
        f'  参数说明：{basename}-details.txt',
        ''
    ]

with open(os.path.join(out, 'README.txt'), 'w', encoding='utf-8') as f:
    f.write('\n'.join(summary))

for filename in os.listdir(out):
    if filename == 'README.txt' or owned.fullmatch(filename):
        target = os.path.join(out, filename)
        if os.path.isfile(target):
            os.chmod(target, 0o600)
PY

    local file link png n=0
    while IFS= read -r -d '' file; do
        link="$(cat "$file")"
        png="${file%.txt}.png"
        qrencode -o "$png" -s 10 -m 4 -l H "$link" || die "二维码生成失败：$png"
        [[ -s "$png" ]] || die "二维码文件为空：$png"
        chmod 600 "$file" "$png"
        n=$((n+1))
    done < <(
        find "$SHARE_DIR" -maxdepth 1 -type f -name 'client-*.txt' -print0 |
        while IFS= read -r -d '' candidate; do
            base="$(basename "$candidate")"
            [[ "$base" =~ ^client-[0-9]{2,3}\.txt$ ]] || continue
            printf '%s\0' "$candidate"
        done | sort -z
    )
    (( n > 0 )) || die '没有生成二维码。'
    chmod 600 "$SHARE_DIR/README.txt"
    chmod 700 "$SHARE_DIR"
    log "已生成 $n 套客户端文件（分享链接、二维码、Xray JSON、Mihomo YAML、中文参数说明），目录：$SHARE_DIR"
}

export_clients_existing() {
    (( EUID == 0 )) || die '请使用 root 运行。'
    command -v python3 >/dev/null 2>&1 || die '缺少 python3。'
    command -v qrencode >/dev/null 2>&1 || die '缺少 qrencode；请先执行 apt-get install -y qrencode。'
    [[ -s "$STATE_FILE" ]] || die "状态文件不存在：$STATE_FILE"
    [[ -s "$XRAY_CONFIG" ]] || die "Xray 配置不存在：$XRAY_CONFIG"

    local metadata
    metadata="$(python3 - "$XRAY_CONFIG" "$STATE_FILE" "$TAG4" "$TAG6" <<'PY'
import json,sys
config_path,state_path,tag4,tag6=sys.argv[1:]
with open(config_path,encoding='utf-8') as f: config=json.load(f)
with open(state_path,encoding='utf-8') as f: state=json.load(f)
if not state.get('publicKey') or not state.get('shortId') or not state.get('clients'):
    raise SystemExit('state.json 缺少公钥、Short ID 或客户端记录')
tags={tag4,tag6}
items=[x for x in config.get('inbounds',[]) if isinstance(x,dict) and x.get('tag') in tags]
if len(items)!=1:
    raise SystemExit('无法唯一定位本项目受管 Xray 入站')
item=items[0]
reality=item.get('streamSettings',{}).get('realitySettings',{})
names=reality.get('serverNames',[])
if item.get('protocol')!='vless' or item.get('streamSettings',{}).get('security')!='reality' or not names:
    raise SystemExit('受管入站不是有效的 VLESS REALITY 配置')
print(names[0]+'\t'+str(item.get('port',443)))
PY
)" || die '无法从现有 Xray 配置读取节点域名和端口。'

    IFS=$'\t' read -r DOMAIN VLESS_PORT <<< "$metadata"
    valid_domain "$DOMAIN" || die '现有 Xray 配置中的 REALITY serverName 无效。'
    valid_port "$VLESS_PORT" || die '现有 Xray 配置中的端口无效。'
    log "从现有 Xray 配置读取节点：$DOMAIN:$VLESS_PORT"
    generate_qr
    log '客户端配置已重新导出；没有重装或重启 Xray。'
}

show_qr() {
    local file link
    if [[ ! -w /dev/tty ]]; then
        warn "当前没有可写终端；二维码已保存为 PNG：${SHARE_DIR}"
        return 0
    fi
    printf '\n\033[1;36m========== 用手机扫描以下 VLESS 二维码 ==========\033[0m\n' > /dev/tty
    printf '支持导入标准 VLESS + REALITY + Vision 链接的客户端；请使用较新版本。\n' > /dev/tty
    while IFS= read -r -d '' file; do
        link="$(cat "$file")"
        printf '\n\033[1;33m%s\033[0m\n' "$(basename "${file%.txt}")" > /dev/tty
        qrencode -t ANSIUTF8 -m 2 "$link" > /dev/tty || warn "终端显示失败：${file%.txt}.png"
        printf '\n' > /dev/tty
    done < <(
        find "$SHARE_DIR" -maxdepth 1 -type f -name 'client-*.txt' -print0 |
        while IFS= read -r -d '' candidate; do
            base="$(basename "$candidate")"
            [[ "$base" =~ ^client-[0-9]{2,3}\.txt$ ]] || continue
            printf '%s\0' "$candidate"
        done | sort -z
    )
    printf '\033[1;36mPNG 文件保存在：%s\033[0m\n\n' "$SHARE_DIR" > /dev/tty
}

main() {
    check_system
    install_dependencies
    install -d -m 0700 "$STATE_DIR" "$SHARE_DIR" "$BACKUP_ROOT"
    TMP_DIR="$(mktemp -d)"
    detect_ips
    detect_ssh_port
    collect_inputs
    verify_dns
    preflight
    backup_xray
    configure_nginx_http
    issue_certificate
    configure_nginx_tls
    install_xray
    load_state
    reconcile_clients
    collect_clients
    build_config
    log '测试 Xray 配置。'
    "$XRAY_BIN" run -test -config "$XRAY_CONFIG_TMP"
    id xray >/dev/null 2>&1 || die 'Xray 官方安装器没有创建 xray 用户。'
    install -d -o root -g xray -m 0750 "$(dirname "$XRAY_CONFIG")"
    install -o root -g xray -m 0640 "$XRAY_CONFIG_TMP" "${XRAY_CONFIG}.new"
    mv -f "${XRAY_CONFIG}.new" "$XRAY_CONFIG"
    systemctl enable xray.service >/dev/null
    systemctl restart xray.service
    systemctl is-active --quiet xray.service || die 'Xray 未处于 active 状态。'
    install_firewall
    install_updater
    generate_qr
    XRAY_COMMITTED=1
    local final_xray_version
    final_xray_version="$(xray_version_line)" || final_xray_version='版本读取失败，请检查 xray version'
    cat <<EOF

============================================================
VLESS + Vision + REALITY 安装完成
============================================================
服务器地址：${DOMAIN}:${VLESS_PORT}
REALITY SNI：${DOMAIN}
REALITY target：${NGINX_TARGET}
Nginx TLS 回落：127.0.0.1:8443
TLS 证书：Let's Encrypt ECDSA P-384
Xray 版本：${final_xray_version}
minClientVer：1.8.2（Mihomo 兼容性设置）
客户端数量：$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["clients"]))' "$STATE_FILE")
监听模式：$([[ "$FAMILY" == 1 ]] && echo IPv4 || [[ "$FAMILY" == 2 ]] && echo IPv6 || echo IPv4+IPv6)
VLESS 固定出站：IPv${EGRESS_FAMILY}（${EGRESS_STRATEGY}）
二维码数量：$(find "$SHARE_DIR" -maxdepth 1 -type f -name 'client-*.png' | wc -l)
二维码 PNG：${SHARE_DIR}
Xray 配置：${XRAY_CONFIG}
密钥及 UUID：${STATE_FILE}
备份目录：${BACKUP_DIR}
自动更新：每周日 04:20（随机延迟 30 分钟）
大陆拦截：geosite:cn + geoip:cn，仅本项目 VLESS 入站
============================================================
请在云厂商安全组放行所选地址族的 TCP ${SSH_PORT}、80、443。
Cloudflare DNS 必须保持 DNS only（灰云）。UDP 443 不修改。
EOF
    show_qr
}

case "${1:-}" in
    --export-clients)
        [[ $# -eq 1 ]] || die '用法：--export-clients'
        export_clients_existing
        ;;
    --help|-h)
        cat <<'HELP'
用法：
  bash vless-reality-auto-install.sh
      安装或更新本项目服务端配置。

  bash vless-reality-auto-install.sh --export-clients
      只根据现有 state.json 和 Xray 配置重新生成客户端文件，不重装或重启 Xray。
HELP
        ;;
    *)
        main "$@"
        ;;
esac
