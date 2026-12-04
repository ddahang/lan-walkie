#!/usr/bin/env bash
# 生成「假签名 IPA」，专供巨魔 TrollStore 直接安装（永久有效，无需 Apple 账号）
# 需在 macOS 上运行（本地 Mac 或 GitHub Actions 的 macos runner）
# 用法：bash build-trollstore.sh
set -euo pipefail
cd "$(dirname "$0")"

echo "== 1/5 检查工具链 =="
xcodebuild -version
for tool in xcodegen ldid; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "安装 $tool ..."
    brew install "$tool"
  fi
done

echo "== 2/5 生成 Xcode 工程 =="
xcodegen --version
xcodegen generate --spec project.yml
echo "--- 工程内容 ---"
ls -1 LanWalkie.xcodeproj
echo "--- 可用 scheme ---"
xcodebuild -list -project LanWalkie.xcodeproj || true

echo "== 3/5 编译（关闭代码签名） =="
rm -rf build/trollstore build/derived
mkdir -p build/trollstore/Payload
set +e
xcodebuild \
  -project LanWalkie.xcodeproj \
  -scheme LanWalkie \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/derived \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  clean build 2>&1 | tee build-xcodebuild.log
STATUS=${PIPESTATUS[0]}
set -e
if [ "$STATUS" -ne 0 ]; then
  echo "❌ xcodebuild 失败（exit $STATUS），以下为错误摘要："
  grep -E "error:|warning: .*deprecated|BUILD FAILED" build-xcodebuild.log | head -60 || true
  exit "$STATUS"
fi

APP="build/derived/Build/Products/Release-iphoneos/LanWalkie.app"
if [ ! -d "$APP" ]; then
  echo "❌ 找不到编译产物：$APP"
  ls -R build/derived/Build/Products 2>/dev/null || true
  exit 1
fi

echo "== 4/5 假签名（ldid） =="
cp -R "$APP" build/trollstore/Payload/
APP2="build/trollstore/Payload/LanWalkie.app"
ldid -S "$APP2/LanWalkie"
find "$APP2" -type f -perm -111 2>/dev/null | while read -r f; do
  ldid -S "$f" >/dev/null 2>&1 || true
done

echo "== 5/5 校验打包前置条件 =="
# 关键：TrollStore 判定 App bundle 要求存在「Payload/xxx.app/」目录条目（末尾带斜杠）。
# 老版本若漏掉目录条目会触发 Parse Error 301。这里显式确保目录存在，并用 -r 让 zip 记录目录条目。
mkdir -p build/trollstore/Payload/LanWalkie.app
test -f "build/trollstore/Payload/LanWalkie.app/LanWalkie" || {
  echo "❌ 主可执行文件缺失"
  exit 1
}
test -f "build/trollstore/Payload/LanWalkie.app/Info.plist" || {
  echo "❌ Info.plist 缺失"
  exit 1
}

echo "== 6/6 打包 IPA =="
# 版本号从 project.yml 读取：以后升级只改 project.yml，文件名自动带新版本号
VERSION=$(grep 'CFBundleShortVersionString' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
IPA_NAME="LanWalkie-ios-v${VERSION}.ipa"
(
  cd build/trollstore
  rm -f "../${IPA_NAME}"
  # -r 递归并保留目录条目；-y 保留符号链接；不打 __MACOSX 垃圾元数据
  zip -qry -x '__MACOSX/*' "../${IPA_NAME}" Payload
)

# 打包后自检：验证 zip 内能找到 Payload/LanWalkie.app/ 目录条目（TrollStore 301 的关键）
echo "== 自检：IPA 结构 =="
python3 - <<'PY'
import zipfile, sys
ipa = "build/LanWalkie-ios-v{}.ipa".format(
    __import__('re').search(r'CFBundleShortVersionString: "([^"]+)"', open('project.yml').read()).group(1))
z = zipfile.ZipFile(ipa)
names = z.namelist()
ok_dir = any(n.startswith('Payload/') and n.count('/') == 2 and n.endswith('.app/') for n in names)
ok_exe = 'Payload/LanWalkie.app/LanWalkie' in names
ok_plist = 'Payload/LanWalkie.app/Info.plist' in names
print("  目录条目 Payload/LanWalkie.app/ :", "OK" if ok_dir else "MISSING")
print("  主可执行文件                     :", "OK" if ok_exe else "MISSING")
print("  Info.plist                       :", "OK" if ok_plist else "MISSING")
if not (ok_dir and ok_exe and ok_plist):
    print("❌ IPA 结构自检失败，TrollStore 可能报 Parse Error 301")
    sys.exit(1)
print("✅ IPA 结构自检通过")
PY

ls -lh "build/${IPA_NAME}"
echo "✅ IPA 已生成：ios/build/${IPA_NAME}"
echo "   传到手机后用巨魔 TrollStore 安装即可（永久有效）"
