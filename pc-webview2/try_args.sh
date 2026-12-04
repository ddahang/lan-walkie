#!/bin/bash
# 依次尝试不同的 Chromium 参数，看哪种能让 WebView2 真正绘制
cd "F:/WorkBuddy_Ai/局域网对讲机/pc-webview2" || exit 1
PY="C:/Users/KANG/AppData/Local/Programs/Python/Python38/python.exe"
export WV2_RUNTIME="E:/Program Files/Clash Verge/Microsoft.WebView2.FixedVersionRuntime.133.0.3065.92.x64"
unset WEBVIEW2_BROWSER_EXECUTABLE_FOLDER ELECTRON_RUN_AS_NODE WV2_SOFT_RENDER WV2_TEST_URL WV2_DEBUG_PORT

kill_app() {
  taskkill //F //IM lanwalkie-wv2.exe >/dev/null 2>&1
  sleep 1
}

try() {
  local name="$1"; local args="$2"
  kill_app
  WV2_ARGS="$args" ./lanwalkie-wv2.exe >/dev/null 2>&1 &
  sleep 12
  echo "### $name  [$args]"
  "$PY" winprint.py "对讲机" 2>/dev/null | grep -E "top:|WIN"
  kill_app
}

try "1 disable-gpu-compositing" "--disable-gpu-compositing"
try "2 swiftshader" "--use-angle=swiftshader --use-gl=angle --disable-gpu-sandbox"
try "3 in-process-gpu" "--in-process-gpu"
try "4 no-sandbox" "--no-sandbox --disable-gpu-sandbox"
