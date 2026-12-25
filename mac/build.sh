#!/bin/bash
# 编译、签名 DeskLink.app；加 --install 装到 /Applications（固定路径，权限不掉）
set -euo pipefail
cd "$(dirname "$0")"
APP=build/DeskLink.app
# 签名身份：环境变量 DESKLINK_SIGN_IDENTITY（兼容旧名 DUOINPUT_SIGN_IDENTITY）→ 本地文件 .sign-identity（不进仓库）→ 都没有就用临时签名 "-"（自己编译自己用足够）
IDENTITY="${DESKLINK_SIGN_IDENTITY:-${DUOINPUT_SIGN_IDENTITY:-}}"
[[ -z "$IDENTITY" && -f .sign-identity ]] && IDENTITY="$(head -1 .sign-identity)"
IDENTITY="${IDENTITY:--}"
SIGNFLAGS=(--timestamp=none)
# Developer ID 要开 hardened runtime + 时间戳，才能过苹果公证
[[ "$IDENTITY" == Developer\ ID* ]] && SIGNFLAGS=(--options runtime --timestamp)

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Apple 芯片和 Intel 各编一份，合成通用版
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target $arch-apple-macos13.0 \
    -module-name DeskLink \
    Sources/*.swift \
    -o "build/DeskLink-$arch"
done
lipo -create build/DeskLink-arm64 build/DeskLink-x86_64 -output "$APP/Contents/MacOS/DeskLink"
rm -f build/DeskLink-arm64 build/DeskLink-x86_64
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
sign() { codesign --force --sign "$IDENTITY" --identifier com.viatree.duoinput "${SIGNFLAGS[@]}" "$APP"; }
if ! sign 2>/tmp/desklink-sign.err; then
  if grep -q errSecInternalComponent /tmp/desklink-sign.err; then
    # SSH 里钥匙串不可用：到图形会话里签
    echo "SSH 里签不了，改到图形会话里签名…"
    ./gui-run.sh /usr/bin/codesign --force --sign "$IDENTITY" --identifier com.viatree.duoinput "${SIGNFLAGS[@]}" "$(pwd)/$APP"
  else
    cat /tmp/desklink-sign.err; exit 1
  fi
fi
rm -f /tmp/desklink-sign.err
codesign --verify --strict "$APP"
echo "编译签名完成：$APP"

if [[ "${1:-}" == "--install" ]]; then
  # 先停掉正在跑的（按 PID）
  # 改名前的旧版 SharedKM.app / DuoInput.app：关掉开机自启、停掉、删掉（配置会被新版自动搬走）
  if [ -d /Applications/SharedKM.app ]; then
    ./gui-run.sh /Applications/SharedKM.app/Contents/MacOS/SharedKM --login-item off 2>/dev/null || true
    for pid in $(pgrep -x SharedKM || true); do kill "$pid" 2>/dev/null || true; done
    sleep 0.5
    rm -rf /Applications/SharedKM.app
    echo "已删掉旧版 SharedKM.app"
  fi
  if [ -d /Applications/DuoInput.app ]; then
    ./gui-run.sh /Applications/DuoInput.app/Contents/MacOS/DuoInput --login-item off 2>/dev/null || true
    for pid in $(pgrep -x DuoInput || true); do kill "$pid" 2>/dev/null || true; done
    sleep 0.5
    rm -rf /Applications/DuoInput.app
    echo "已删掉旧版 DuoInput.app"
  fi
  for pid in $(pgrep -x DeskLink || true); do
    kill "$pid" 2>/dev/null || true
  done
  sleep 0.5
  rm -rf /Applications/DeskLink.app
  cp -R "$APP" /Applications/DeskLink.app
  echo "已安装到 /Applications/DeskLink.app"
  # 装完马上拉起来（12-21 联调发现：只装不启动，Mac 端就一直不在线）；--debug 由第二个参数决定
  open -g -a /Applications/DeskLink.app --args ${2:-}
  echo "已启动"
fi
