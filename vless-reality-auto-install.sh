#!/usr/bin/env bash
set -Eeuo pipefail

# VLESS + REALITY + Vision installer for Debian/Ubuntu systemd VPS.
# This script manages only its tagged Xray inbounds and its own iptables chains.
SCRIPT_VERSION="2.0.0"
XRAY_INSTALLER_URL="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
XRAY_BIN="/usr/local/bin/xray"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
STATE_DIR="/root/vless-reality"
STATE_FILE="${STATE_DIR}/state.json"
SHARE_DIR="${STATE_DIR}/share"
BACKUP_ROOT="${STATE_DIR}/backups"
FW_SCRIPT="/usr/local/sbin/vless-reality-firewall"
FW_UNIT="/etc/systemd/system/vless-reality-firewall.service"
UPDATE_SCRIPT="/usr/local/sbin/vless-reality-xray-update"
UPDATE_SERVICE="/etc/systemd/system/vless-reality-xray-update.service"
UPDATE_TIMER="/etc/systemd/system/vless-reality-xray-update.timer"
SSH_PORT=10085
VLESS_PORT=443
FLOW="xtls-rprx-vision"
TAG4="vless-reality-v4-in"
TAG6="vless-reality-v6-in"
TMP_DIR=""

log(){ printf '\033[32m[INFO]\033[0m %s\n' "$*"; }
warn(){ printf '\033[33m[WARN]\033[0m %s\n' "$*" >&2; }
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
 VLESS + REALITY + Vision 自动安装 / 增量配置  v${SCRIPT_VERSION}
============================================================
固定参数：TCP ${VLESS_PORT} / VLESS + REALITY + Vision
SSH 防火墙放行：TCP ${SSH_PORT}（不会修改 sshd 配置）
不申请证书、不安装 Certbot/Nginx、不开放 TCP 80。
UDP ${VLESS_PORT} 完全不处理，不检查、不开放、不关闭、不修改。
仅管理本脚本自己的 Xray inbound tag 和 iptables chain。
不会配置 SOCKS5 住宅落地或上游代理；Xray 默认 direct 出站。
============================================================
EOF

log '安装基础依赖...'
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl ca-certificates openssl python3 iproute2 iptables qrencode
unset DEBIAN_FRONTEND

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
REALITY 目标站点与连接域名是两回事。
请输入你选定的真实 TLS 目标域名（不要填写自己的 VPS 子域名）。
脚本将使用该域名:443 作为 dest，并将同一域名写入 serverNames。
目标站点应能从 VPS 正常访问 443，且其 TLS 证书覆盖该域名。
EOF
REALITY_SNI="$(ask '输入 REALITY 目标域名/SNI（例如 www.example.org）')"
REALITY_SNI="${REALITY_SNI,,}"; REALITY_SNI="${REALITY_SNI%.}"
valid_domain "$REALITY_SNI" || fail 'REALITY SNI 域名格式不正确。'
REALITY_SNI="$(python3 - "$REALITY_SNI" <<'PY'
import sys
print(sys.argv[1].encode('idna').decode('ascii').lower())
PY
)"
REALITY_TARGET="${REALITY_SNI}:443"
[[ "$REALITY_SNI" != "$CONNECT_DOMAIN" ]] || warn '你输入的 REALITY SNI 与 VPS 连接域名相同；请确认这确实是你想使用的真实 TLS 目标站点。'

log '检查自有连接域名的 DNS 指向...'
python3 - "$CONNECT_DOMAIN" "$FAMILY" "${SERVER_IPV4:-}" "${SERVER_IPV6:-}" <<'PY'
import socket,sys
name,fam,ip4,ip6=sys.argv[1:]
def get(af):
 try:return sorted({x[4][0].split('%')[0] for x in socket.getaddrinfo(name,None,af,socket.SOCK_STREAM)})
 except OSError:return []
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
  # Re-running this installer is allowed only when every TCP/443 listener is
  # the Xray process and this config already contains one of our managed tags.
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
if ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -Eq '(^|\]):10085$|:10085$'; then log '检测到 TCP 10085 正在监听。'; else warn '未检测到 TCP 10085 监听；脚本只放行防火墙，不会更改 SSH 配置。'; fi

# Install Xray if missing. Preserve the existing config before invoking upstream installer.
if [[ -f "$XRAY_CONFIG" ]]; then
  cp -a "$XRAY_CONFIG" "$BACKUP_ROOT/config-pre-install-$(date +%Y%m%d-%H%M%S).json"
fi
if [[ ! -x "$XRAY_BIN" ]] || ! systemctl cat xray.service >/dev/null 2>&1; then
  log '安装 / 补齐 Xray-core 与 systemd 服务...'
  curl -fL --retry 3 --connect-timeout 10 "$XRAY_INSTALLER_URL" -o "$TMP_DIR/install-release.sh"
  chmod 700 "$TMP_DIR/install-release.sh"
  bash "$TMP_DIR/install-release.sh" install --without-geodata
fi
[[ -x "$XRAY_BIN" ]] || fail 'Xray 安装后未找到 /usr/local/bin/xray。'
log "Xray：$($XRAY_BIN version | head -n 1)"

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
  # Refuse an unsafe migration: an older tagged inbound may contain credentials
  # that are not represented in this script's private state file.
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
text=open(sys.argv[1],encoding='utf-8',errors='replace').read(); vals={}
for line in text.splitlines():
 m=re.match(r'\s*([^:]+):\s*(\S+)\s*$',line)
 if m:
  k=re.sub(r'[^a-z]','',m.group(1).lower()); v=m.group(2)
  if k in ('privatekey','private'): vals['privateKey']=v
  elif k in ('password','publickey','public'): vals['publicKey']=v
if not vals.get('privateKey') or not vals.get('publicKey'): raise SystemExit('无法解析 xray x25519 的 PrivateKey/Password(PublicKey) 输出')
vals.update(shortId=secrets.token_hex(8),clients=[])
with open(sys.argv[2],'w') as f: json.dump(vals,f,indent=2); f.write('\n')
PY
  chmod 600 "$STATE_FILE"
fi

# Reconcile clients from the managed inbounds into private state. Refuse to
# replace a managed REALITY identity if the state and live config disagree.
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

# Build a merged Xray config: preserve all unrelated top-level keys and inbounds.
CONFIG_TMP="$TMP_DIR/config.json"
python3 - "$XRAY_CONFIG" "$CONFIG_TMP" "$STATE_FILE" "$FAMILY" "$REALITY_TARGET" "$REALITY_SNI" "$TAG4" "$TAG6" <<'PY'
import copy,json,os,sys
src,out,state_path,family,target,sni,tag4,tag6=sys.argv[1:]
if os.path.exists(src):
 try: cfg=json.load(open(src))
 except Exception as e: raise SystemExit(f'现有 Xray 配置不是合法 JSON，拒绝覆盖：{e}')
else: cfg={}
if not isinstance(cfg,dict): raise SystemExit('Xray 配置根节点必须是 JSON object')
if 'inbounds' not in cfg: cfg['inbounds']=[]
if not isinstance(cfg['inbounds'],list): raise SystemExit('现有 inbounds 不是数组，拒绝修改')
state=json.load(open(state_path)); clients=[{'id':c['id'],'flow':'xtls-rprx-vision','email':c['email']} for c in state['clients']]
managed={tag4,tag6}
for item in cfg['inbounds']:
 if isinstance(item,dict) and item.get('tag') in managed:
  if item.get('protocol')!='vless': raise SystemExit(f"tag {item.get('tag')} 已存在但不是 VLESS，拒绝覆盖")
  ss=item.get('streamSettings',{})
  if ss.get('security')!='reality': raise SystemExit(f"tag {item.get('tag')} 已存在但不是 REALITY，拒绝覆盖")
base={'port':443,'protocol':'vless','settings':{'clients':clients,'decryption':'none'},'streamSettings':{'network':'raw','security':'reality','realitySettings':{'show':False,'target':target,'serverNames':[sni],'privateKey':state['privateKey'],'shortIds':[state['shortId']]}}}
for tag,listen,enabled in ((tag4,'0.0.0.0',family in ('1','3')),(tag6,'::',family in ('2','3'))):
 found=[i for i,x in enumerate(cfg['inbounds']) if isinstance(x,dict) and x.get('tag')==tag]
 if len(found)>1: raise SystemExit(f'发现重复的受管 inbound tag：{tag}，拒绝继续')
 # Refresh an already-managed family even when it is not selected this run;
 # only create a missing family when the user selected it. Never delete it.
 if enabled or found:
  item=copy.deepcopy(base); item.update(tag=tag,listen=listen)
  if found: cfg['inbounds'][found[0]]=item
  elif enabled: cfg['inbounds'].append(item)
if not cfg.get('outbounds'):
 cfg['outbounds']=[{'protocol':'freedom','tag':'direct'}]
with open(out,'w') as f: json.dump(cfg,f,ensure_ascii=False,indent=2); f.write('\n')
PY

BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
if [[ -f "$XRAY_CONFIG" ]]; then cp -a "$XRAY_CONFIG" "$BACKUP_DIR/config.json.before"; fi
log '执行 Xray 配置测试...'
"$XRAY_BIN" run -test -config "$CONFIG_TMP" || fail 'Xray 配置测试失败；现有配置未替换。'
install -d -o root -g "$(id -gn xray 2>/dev/null || echo root)" -m 0750 "$(dirname "$XRAY_CONFIG")"
install -o root -g "$(id -gn xray 2>/dev/null || echo root)" -m 0640 "$CONFIG_TMP" "${XRAY_CONFIG}.new"
mv -f "${XRAY_CONFIG}.new" "$XRAY_CONFIG"

# Dedicated iptables chains: do not flush INPUT, change default policies, or save/overwrite global rulesets.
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

# Weekly Xray core update with binary/config backup, config test and rollback on failure.
cat > "$UPDATE_SCRIPT" <<'UPD'
#!/usr/bin/env bash
set -Eeuo pipefail
XRAY_BIN=/usr/local/bin/xray
XRAY_CONFIG=/usr/local/etc/xray/config.json
INSTALLER_URL=https://github.com/XTLS/Xray-install/raw/main/install-release.sh
STATE_DIR=/root/vless-reality
BACKUP="$STATE_DIR/backups/update-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP"; chmod 700 "$BACKUP"
[[ -x "$XRAY_BIN" ]] || exit 1
cp -a "$XRAY_BIN" "$BACKUP/xray.before"
[[ -f "$XRAY_CONFIG" ]] && cp -a "$XRAY_CONFIG" "$BACKUP/config.json.before"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
curl -fL --retry 3 --connect-timeout 10 "$INSTALLER_URL" -o "$TMP/install-release.sh"
chmod 700 "$TMP/install-release.sh"
if ! bash "$TMP/install-release.sh" install --without-geodata --manually-restart-later; then
 cp -a "$BACKUP/xray.before" "$XRAY_BIN"; systemctl restart xray || true; exit 1
fi
if ! "$XRAY_BIN" run -test -config "$XRAY_CONFIG"; then
 cp -a "$BACKUP/xray.before" "$XRAY_BIN"; [[ -f "$BACKUP/config.json.before" ]] && cp -a "$BACKUP/config.json.before" "$XRAY_CONFIG"
 systemctl restart xray || true; exit 1
fi
if ! systemctl restart xray; then
 cp -a "$BACKUP/xray.before" "$XRAY_BIN"; [[ -f "$BACKUP/config.json.before" ]] && cp -a "$BACKUP/config.json.before" "$XRAY_CONFIG"
 systemctl restart xray || true; exit 1
fi
systemctl is-active --quiet xray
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

# Restart Xray and rollback config if service startup fails.
if ! systemctl restart xray; then
 err 'Xray 启动失败，尝试恢复配置备份。'
 if [[ -f "$BACKUP_DIR/config.json.before" ]]; then cp -a "$BACKUP_DIR/config.json.before" "$XRAY_CONFIG"; systemctl restart xray || true; fi
 fail 'Xray 启动失败；请检查 journalctl -u xray。'
fi
systemctl is-active --quiet xray || fail 'Xray 服务未处于 active 状态。'

# Export links and QR codes. Use the user's own CF domain as address, SNI remains the REALITY target.
python3 - "$STATE_FILE" "$SHARE_DIR" "$CONNECT_DOMAIN" "$REALITY_SNI" "$FAMILY" "${SERVER_IPV4:-}" "${SERVER_IPV6:-}" "$VLESS_PORT" <<'PY'
import json,os,sys,urllib.parse
state_path,out,domain,sni,fam,ip4,ip6,port=sys.argv[1:]
x=json.load(open(state_path)); os.makedirs(out,mode=0o700,exist_ok=True)
readme=['VLESS + REALITY + Vision share bundle',f'Connection domain: {domain}',f'REALITY SNI: {sni}',f'Client count: {len(x["clients"])}','Keep this directory private.']
for c in x['clients']:
 for label,host in [('Domain',domain)]+([('IPv4',ip4)] if fam in ('1','3') else [])+([('IPv6',ip6)] if fam in ('2','3') else []):
  if not host: continue
  h=f'[{host}]' if ':' in host else host
  q=urllib.parse.urlencode([('encryption','none'),('flow','xtls-rprx-vision'),('security','reality'),('sni',sni),('fp','chrome'),('pbk',x['publicKey']),('sid',x['shortId']),('type','tcp')])
  link=f'vless://{c["id"]}@{h}:{port}?{q}#{urllib.parse.quote(c["remark"]+"-"+label,safe="")}'
  name=f'{c["remark"]}-{label}'
  open(os.path.join(out,name+'.txt'),'w').write(link+'\n')
  readme.append(f'{name}: {link}')
open(os.path.join(out,'README.txt'),'w').write('\n'.join(readme)+'\n')
PY
find "$SHARE_DIR" -maxdepth 1 -type f -name '*.txt' -print0 | while IFS= read -r -d '' f; do qrencode -o "${f%.txt}.png" -s 4 -m 2 "$(cat "$f")"; chmod 600 "$f" "${f%.txt}.png"; done
chmod 600 "$SHARE_DIR"/*

cat <<EOF

============================================================
 VLESS + REALITY + Vision 配置完成
============================================================
Xray：$($XRAY_BIN version | head -n 1)
服务：$(systemctl is-active xray)
连接域名：${CONNECT_DOMAIN}
REALITY SNI / dest：${REALITY_SNI} / ${REALITY_TARGET}
监听：TCP ${VLESS_PORT}
SSH 防火墙放行：TCP ${SSH_PORT}
客户端账号总数：$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["clients"]))' "$STATE_FILE")
配置：${XRAY_CONFIG}
密钥/账号状态：${STATE_FILE}
分享链接与二维码：${SHARE_DIR}
备份：${BACKUP_DIR}
自动更新：vless-reality-xray-update.timer（每周日 04:20，随机延迟）
防火墙：独立 iptables chain；只处理 TCP ${SSH_PORT}/${VLESS_PORT} 和 ICMP Echo Request。

重要：脚本不会开放 TCP 80 或 UDP 443，不申请证书，不配置 SOCKS5 落地。
请同时在 VPS 云安全组放行 TCP ${SSH_PORT} 和 TCP ${VLESS_PORT}。
Xray 默认出站为 VPS direct，尚未配置住宅 SOCKS5 出口。
============================================================
EOF
