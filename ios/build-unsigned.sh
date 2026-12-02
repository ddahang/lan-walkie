#!/usr/bin/env bash
# 生成「未签名 IPA」，供 Windows 上 AltStore/AltServer 用免费 Apple ID 侧载（7 天有效）
# 仍需 macOS 运行（可用 GitHub Actions macos runner）
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v xcodegen >/dev/null 2>&1; then
  brew install xcodegen
fi

xcodegen generate
rm -rf build/unsigned
mkdir -p build/unsigned/Payload

xcodebuild \
  -project LanWalkie.xcodeproj \
  -scheme LanWalkie \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/derived \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  clean build

cp -R build/derived/Build/Products/Release-iphoneos/LanWalkie.app build/unsigned/Payload/
cd build/unsigned
zip -qry ../LanWalkie-unsigned.ipa Payload
echo "✅ 未签名 IPA 已生成：ios/build/LanWalkie-unsigned.ipa"
echo "   在 Windows 上用 AltServer + 免费 Apple ID 安装（7 天后需重签）"
