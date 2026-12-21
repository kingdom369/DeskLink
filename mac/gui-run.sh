#!/bin/bash
# 在当前用户的图形会话（gui/<uid> 域）里跑一条命令并等它结束，打印输出、返回退出码。
# 用途：SSH 里钥匙串不可用（codesign 报 errSecInternalComponent），图形会话里是解锁的。
set -uo pipefail
LABEL="com.viatree.sharedkm.guirun.$$"
WORK="$(cd "$(dirname "$0")/.." && pwd)/var"
mkdir -p "$WORK"
OUT="$WORK/guirun.$$.out"
RC="$WORK/guirun.$$.rc"
PLIST="$WORK/guirun.$$.plist"
CMD=""
for a in "$@"; do CMD+=" $(printf '%q' "$a")"; done
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>-c</string>
<string>$(printf '%s' "$CMD" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g') ; echo \$? &gt; $RC</string></array>
<key>StandardOutPath</key><string>$OUT</string>
<key>StandardErrorPath</key><string>$OUT</string>
<key>RunAtLoad</key><true/>
</dict></plist>
EOF
rm -f "$OUT" "$RC"
launchctl bootstrap "gui/$(id -u)" "$PLIST" || { echo "launchctl bootstrap 失败"; rm -f "$PLIST"; exit 90; }
for _ in $(seq 1 600); do
  [[ -f "$RC" ]] && break
  sleep 0.2
done
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
cat "$OUT" 2>/dev/null
code=$(cat "$RC" 2>/dev/null || echo 91)
rm -f "$OUT" "$RC" "$PLIST"
exit "$code"
