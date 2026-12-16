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
