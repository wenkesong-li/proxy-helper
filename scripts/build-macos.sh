#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

OUT_DIR="$ROOT_DIR/release"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$OUT_DIR/ProxyHelper.app/Contents/MacOS" "$OUT_DIR/ProxyHelper.app/Contents/Resources"

echo "[1/5] 编译 Apple Silicon (arm64) 与 Intel (x86_64) 架构切片..."
swiftc -O -target arm64-apple-macosx12.0 source/main.swift -o "$TMP_DIR/ProxyHelper-arm64"
swiftc -O -target x86_64-apple-macosx14.0 source/main.swift -o "$TMP_DIR/ProxyHelper-x86_64"

echo "[2/5] 执行内置自动化自检套件 (--self-test)..."
"$TMP_DIR/ProxyHelper-arm64" --self-test

echo "[3/5] 合并 Universal Binary 并生成 Retina 应用图标..."
lipo -create "$TMP_DIR/ProxyHelper-arm64" "$TMP_DIR/ProxyHelper-x86_64" -output "$OUT_DIR/ProxyHelper.app/Contents/MacOS/ProxyHelper"
chmod +x "$OUT_DIR/ProxyHelper.app/Contents/MacOS/ProxyHelper"
iconutil -c icns source/ProxyHelper.iconset -o "$OUT_DIR/ProxyHelper.app/Contents/Resources/ProxyHelper.icns"

cat > "$OUT_DIR/ProxyHelper.app/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key>
  <string>代理配置助手</string>
  <key>CFBundleExecutable</key>
  <string>ProxyHelper</string>
  <key>CFBundleIconFile</key>
  <string>ProxyHelper</string>
  <key>CFBundleIdentifier</key>
  <string>local.proxyhelper.macos</string>
  <key>CFBundleName</key>
  <string>代理配置助手</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>5.1.0</string>
  <key>CFBundleVersion</key>
  <string>5.1.0</string>
  <key>LSMinimumSystemVersion</key>
  <string>12.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

echo "[4/5] 执行 Ad-hoc 代码签名与完整性校验..."
codesign --force --deep --sign - "$OUT_DIR/ProxyHelper.app"
codesign --verify --deep --strict "$OUT_DIR/ProxyHelper.app"

echo "[5/5] 打包发行压缩包 ProxyHelper-macOS-universal.zip..."
rm -f "$OUT_DIR/ProxyHelper-macOS-universal.zip"
ditto -c -k --sequesterRsrc --keepParent "$OUT_DIR/ProxyHelper.app" "$OUT_DIR/ProxyHelper-macOS-universal.zip"

echo "构建完成: $OUT_DIR/ProxyHelper-macOS-universal.zip"
lipo -info "$OUT_DIR/ProxyHelper.app/Contents/MacOS/ProxyHelper"
