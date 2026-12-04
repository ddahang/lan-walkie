#!/bin/bash
cd "F:/WorkBuddy_Ai/局域网对讲机/pc-webview2" || exit 1
PY="C:/Users/KANG/AppData/Local/Programs/Python/Python38/python.exe"
export WV2_RUNTIME="E:/Program Files/Clash Verge/Microsoft.WebView2.FixedVersionRuntime.133.0.3065.92.x64"
unset WEBVIEW2_BROWSER_EXECUTABLE_FOLDER ELECTRON_RUN_AS_NODE WV2_SOFT_RENDER WV2_TEST_URL WV2_DEBUG_PORT

kill_app() { taskkill //F //IM lanwalkie-wv2.exe >/dev/null 2>&1; sleep 1; }

try() {
  local name="$1"; local args="$2"
  kill_app
  WV2_ARGS="$args" ./lanwalkie-wv2.exe >/dev/null 2>&1 &
  sleep 12
  echo "### $name  [$args]"
  "$PY" winprint.py "对讲机" 2>/dev/null | grep -E "top:|WIN"
  kill_app
}

try "A 仅 no-sandbox" "--no-sandbox"
try "B 仅 disable-gpu-sandbox" "--disable-gpu-sandbox"
