#!/bin/bash
# 編譯 app 並製作 .dmg 安裝檔
set -euo pipefail
cd "$(dirname "$0")"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "需要 Apple 的開發工具，請先執行：xcode-select --install"
  exit 1
fi
for tool in ffmpeg exiftool; do
  command -v "$tool" >/dev/null || echo "提醒：還沒安裝 $tool，請執行 brew install ffmpeg exiftool"
done

APP="build/貓貓壓縮器.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns RunCat.png "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>CatCompress</string>
  <key>CFBundleIdentifier</key><string>local.videoshrink</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleName</key><string>貓貓壓縮器</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.7</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_TW</string>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPhotoLibraryUsageDescription</key><string>讀取你選擇的照片和影片，壓縮後寫回圖庫。舊檔只有在你確認後才會刪除。</string>
  <key>NSPhotoLibraryAddUsageDescription</key><string>把壓縮後的照片和影片寫回圖庫。</string>
</dict></plist>
PLIST

echo "編譯中…"
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos11.0" \
  Core.swift Images.swift LiveMovie.swift Library.swift MarqueeGrid.swift AssetDetail.swift App.swift ImagesView.swift LibraryView.swift RunningCat.swift -o "$APP/Contents/MacOS/CatCompress"
codesign --force --sign - "$APP"

echo "製作安裝檔…"
STAGE="build/dmg"
DMG="貓貓壓縮器.dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "貓貓壓縮器" -srcfolder "$STAGE" -format UDZO -ov "$DMG" >/dev/null
rm -rf build

echo "完成！安裝檔：$(pwd)/$DMG"
open "$DMG"
