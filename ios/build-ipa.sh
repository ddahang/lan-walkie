#!/usr/bin/env bash
# macOS 本地一键打包 IPA（部署目标 iOS 15.0）
# 用法：
#   export TEAM_ID=你的TeamID
#   export PROFILE_NAME=你的ProvisioningProfile名称
#   export SIGN_IDENTITY="iPhone Distribution: YOUR TEAM (TEAMID)"
#   export EXPORT_METHOD=ad-hoc        # 或 app-store / development
#   bash build-ipa.sh
set -euo pipefail

TEAM_ID="${TEAM_ID:?请设置 TEAM_ID}"
PROFILE_NAME="${PROFILE_NAME:?请设置 PROFILE_NAME}"
SIGN_IDENTITY="${SIGN_IDENTITY:?请设置 SIGN_IDENTITY}"
EXPORT_METHOD="${EXPORT_METHOD:-ad-hoc}"
BUNDLE_ID="com.kang.walkie"

cd "$(dirname "$0")"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "安装 XcodeGen..."
  brew install xcodegen
fi

xcodegen generate
rm -rf build
mkdir -p build/ipa

xcodebuild \
  -project LanWalkie.xcodeproj \
  -scheme LanWalkie \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath build/LanWalkie.xcarchive \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  PROVISIONING_PROFILE_SPECIFIER="$PROFILE_NAME" \
  CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
  clean archive

cat > build/ExportOptions.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>${EXPORT_METHOD}</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>compileBitcode</key><false/>
  <key>stripSwiftSymbols</key><true/>
  <key>uploadSymbols</key><false/>
</dict>
</plist>
EOF

xcodebuild -exportArchive \
  -archivePath build/LanWalkie.xcarchive \
  -exportPath build/ipa \
  -exportOptionsPlist build/ExportOptions.plist

echo "✅ IPA 已生成："
ls -lh build/ipa/*.ipa
