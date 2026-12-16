#!/usr/bin/env bash
set -Eeuo pipefail

# VLESS + Vision + REALITY; own Nginx fallback; Debian/Ubuntu + systemd.
# QR payload is a standard vless:// share URI (not the server JSON config).

XRAY_INSTALLER_URL='https://github.com/XTLS/Xray-install/raw/main/install-release.sh'
XRAY_BIN='/usr/local/bin/xray'
XRAY_CONFIG='/usr/local/etc/xray/config.json'
XRAY_DATA='/usr/local/share/xray'
XRAY_MIN_VERSION='26.9.8'
REALITY_MIN_CLIENT_VERSION='26.3.27'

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
DOMAIN=''
EMAIL=''
ACTIVE_TAG=''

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

valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
normalise_ip() {
    python3 - "$1" "$2" <<'PY'
import ipaddress,sys
try: ip=ipaddress.ip_address(sys.argv[1].strip())
except ValueError: raise SystemExit(1)
if ip.version != int(sys.argv[2]) or not ip.is_global: raise SystemExit(1)
print(ip.compressed)
PY
}
valid_domain() {
    python3 - "$1" <<'PY'
import re,sys
s=sys.argv[1].strip().rstrip('.')
try: s=s.encode('idna').decode('ascii')
except Exception: raise SystemExit(1)
label=re.compile(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$')
raise SystemExit(0 if len(s)<=253 and len(s.split('.'))>=2 and all(label.fullmatch(x) for x in s.split('.')) else 1)
