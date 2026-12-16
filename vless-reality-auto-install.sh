#!/usr/bin/env bash
set -Eeuo pipefail

# Fetch the current main-branch files and generate a corrected full installer + README.
# This script does NOT execute the installer and does NOT modify the running Xray service.

RAW_BASE='https://raw.githubusercontent.com/qy3108/vless-reality-auto-install/main'
OUT_DIR="${1:-./vless-reality-fixed}"

command -v curl >/dev/null 2>&1 || { echo 'Missing dependency: curl' >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo 'Missing dependency: python3' >&2; exit 1; }
command -v bash >/dev/null 2>&1 || { echo 'Missing dependency: bash' >&2; exit 1; }

if [[ -e "$OUT_DIR" ]]; then
    echo "Refusing to overwrite existing output directory: $OUT_DIR" >&2
    echo "Choose another output path, for example: bash $0 ./vless-reality-fixed-2" >&2
    exit 1
fi

TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT
mkdir -p "$OUT_DIR"

curl -fL --retry 3 --connect-timeout 10 "$RAW_BASE/vless-reality-auto-install.sh" -o "$TMP_DIR/vless-reality-auto-install.sh"
curl -fL --retry 3 --connect-timeout 10 "$RAW_BASE/README.md" -o "$TMP_DIR/README.md"

python3 - "$TMP_DIR/vless-reality-auto-install.sh" "$TMP_DIR/README.md" "$OUT_DIR" <<'PY'
from pathlib import Path
import sys

script_path, readme_path, out_dir = map(Path, sys.argv[1:])
script = script_path.read_text(encoding="utf-8")
readme = readme_path.read_text(encoding="utf-8")


def replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise SystemExit(
            f"Patch aborted: expected exactly one occurrence for {label}, found {count}. "
            "The upstream file may have changed; no partially patched file was written."
        )
    return text.replace(old, new, 1)


# 1) Explicitly set minClientVer to the current upstream floor, and preserve the
#    highest value already used by either of this project's managed inbounds.
old_min_block = """# Xray 26.7.11+ defaults an omitted minClientVer to 26.3.27.
# Keep this upstream default; do not set a lower compatibility value such as 1.0.0.
base={"""
new_min_block = """# Set the current Xray REALITY minimum explicitly instead of relying on an implicit default.
# If either managed inbound already has a higher minimum, preserve the highest one.
def parse_min_client_version(value, tag):
    if not isinstance(value, str):
        raise SystemExit(f\"tag {tag} 的 minClientVer 不是字符串，拒绝覆盖。\")
    parts=value.split('.')
    if len(parts)!=3 or any((not part.isdigit()) or int(part)>255 for part in parts):
        raise SystemExit(f\"tag {tag} 的 minClientVer 格式无效：{value}；应为 x.y.z 且每段不超过 255。\")
    return tuple(int(part) for part in parts)

minimum_client_version=(26,3,27)
for inbound in config['inbounds']:
    if not isinstance(inbound,dict) or inbound.get('tag') not in managed_tags:
        continue
    reality=inbound.get('streamSettings',{}).get('realitySettings',{})
    if not isinstance(reality,dict):
        continue
    previous=reality.get('minClientVer')
    if previous not in (None,''):
        candidate=parse_min_client_version(previous,inbound.get('tag','unknown'))
        minimum_client_version=max(minimum_client_version,candidate)
min_client_ver='.'.join(str(part) for part in minimum_client_version)

base={"""
script = replace_once(script, old_min_block, new_min_block, "explicit minClientVer calculation")

old_short_ids = "            'shortIds':[state['shortId']]\n"
new_short_ids = "            'shortIds':[state['shortId']],\n            'minClientVer':min_client_ver\n"
script = replace_once(script, old_short_ids, new_short_ids, "REALITY minClientVer field")

# 2) Promote AsIs/IPIfNonMatch to IPOnDemand so the geoip:cn rule can resolve
#    domains to destination IPs before later domain rules select another route.
old_strategy = """strategy=routing.get('domainStrategy','AsIs')
if strategy in (None,'','AsIs'):
    routing['domainStrategy']='IPIfNonMatch'
elif strategy not in ('IPIfNonMatch','IPOnDemand'):
    raise SystemExit(f'不支持当前 routing.domainStrategy：{strategy}')"""
new_strategy = """strategy=routing.get('domainStrategy','AsIs')
if strategy in (None,'','AsIs','IPIfNonMatch'):
    routing['domainStrategy']='IPOnDemand'
elif strategy!='IPOnDemand':
    raise SystemExit(f'不支持当前 routing.domainStrategy：{strategy}')"""
script = replace_once(script, old_strategy, new_strategy, "routing.domainStrategy IPOnDemand")

# 3) Make the saved QR PNG match the README's large-module, quiet-zone and ECC settings.
old_qr = '    qrencode -o "${file%.txt}.png" -s 4 -m 2 "$link"\n'
new_qr = '    qrencode -o "${file%.txt}.png" -s 10 -m 4 -l M "$link"\n'
script = replace_once(script, old_qr, new_qr, "PNG QR quality settings")

# Keep README statements aligned with what the script actually does.
old_terminal_qr = "安装完成时也会在 SSH 终端显示二维码。终端优先使用黑白 ANSI 背景块渲染，每个 QR 模块占两个字符宽度，以改善终端字符比例和识别率。若当前终端列数不足，脚本会提示并退回紧凑终端格式；建议扩大 SSH 窗口，或直接扫描 `/root/vless-reality/share/` 中对应的 PNG 文件。终端自动换行可能破坏二维码，不能把被换行的二维码当作有效图像。"
new_terminal_qr = "安装完成时也会在 SSH 终端显示二维码，使用 `qrencode` 的 `ANSIUTF8` 字符输出。不同 SSH 终端、字体和自动换行可能影响二维码宽高比例，因此终端二维码仅作快速查看；正式扫描时优先使用 `/root/vless-reality/share/` 中对应的 PNG 文件。PNG 使用较大模块、四模块静区和中等级别纠错。"
readme = replace_once(readme, old_terminal_qr, new_terminal_qr, "terminal QR description")

old_backup_claim = "- 安装事务成功提交后，保留最近 8 份安装备份；每周更新成功后，保留最近 8 份更新备份。清理只在成功后进行，不会先删除本次失败回滚所需的备份。"
new_backup_claim = "- 安装和每周更新前都会创建备份，保存在 `/root/vless-reality/backups/`。当前脚本不会自动删除历史备份；请定期检查磁盘空间，确认不再需要后再手动清理旧备份。"
readme = replace_once(readme, old_backup_claim, new_backup_claim, "backup retention statement")

# Assertions: fail closed if the resulting files do not contain the intended changes.
for needle, label in [
    ("'minClientVer':min_client_ver", "explicit minClientVer"),
    ("minimum_client_version=(26,3,27)", "26.3.27 baseline"),
    ("routing['domainStrategy']='IPOnDemand'", "IPOnDemand routing"),
    ('-s 10 -m 4 -l M', "high quality QR PNG"),
]:
    if needle not in script:
        raise SystemExit(f"Patch verification failed: missing {label}")

out_dir.mkdir(parents=True, exist_ok=True)
(out_dir / "vless-reality-auto-install.sh").write_text(script, encoding="utf-8")
(out_dir / "README.md").write_text(readme, encoding="utf-8")
PY

chmod 700 "$OUT_DIR/vless-reality-auto-install.sh"
bash -n "$OUT_DIR/vless-reality-auto-install.sh"

printf '\nGenerated files:\n'
ls -lh "$OUT_DIR/vless-reality-auto-install.sh" "$OUT_DIR/README.md"
printf '\nChecks:\n'
echo '[OK] bash -n passed'
grep -nE "minClientVer|domainStrategy.*IPOnDemand|qrencode -o" "$OUT_DIR/vless-reality-auto-install.sh" | tail -10
printf '\nImportant: this generated files only; it did not run the installer or change the server.\n'
