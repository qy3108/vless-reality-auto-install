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
Xray：$($XRAY_BIN version | head -n 1)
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
