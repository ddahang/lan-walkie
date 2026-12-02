#!/usr/bin/env bash
# 生成「假签名 IPA」，专供巨魔 TrollStore 直接安装（永久有效，无需 Apple 账号）
# 仍需 macOS 运行（可用 GitHub Actions macos runner）
# 用法：bash build-trollstore.sh
set -euo pipefail
cd "$(dirname "$0")"

for tool in xcodegen ldid; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "安装 $tool..."
    brew install "$tool"
  fi
done

xcodegen generate
rm -rf build/trollstore
mkdir -p build/trollstore/Payload

xcodebuild \
  -project LanWalkie.xcodeproj \
  -scheme LanWalkie \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/derived \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  clean build

APP_PATH="build/derived/Build/Products/Release-iphoneos/LanWalkie.app"
if [ ! -d "$APP_PATH" ]; then
  echo "❌ 找不到编译产物：$APP_PATH"
  exit 1
fi

cp -R "$APP_PATH" build/trollstore/Payload/

# TrollStore 要求 ldid 假签名（空 entitlements 即可）
ldid -S build/trollstore/Payload/LanWalkie.app

cd build/trollstore
zip -qry ../LanWalkie-TrollStore.ipa Payload
echo "✅ IPA 已生成：ios/build/LanWalkie-TrollStore.ipa"
echo "   传输到手机后用巨魔 TrollStore 安装即可（永久有效）"
