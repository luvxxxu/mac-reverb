#!/bin/bash
# 울림(Ullim) 앱 번들을 build/Ullim.app 에 만든다.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --product Ullim

APP="build/Ullim.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp ".build/release/Ullim" "$APP/Contents/MacOS/Ullim"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>local.ullim.reverb</string>
    <key>CFBundleName</key>
    <string>Ullim</string>
    <key>CFBundleDisplayName</key>
    <string>울림</string>
    <key>CFBundleExecutable</key>
    <string>Ullim</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.2</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAudioCaptureUsageDescription</key>
    <string>재생 중인 소리에 리버브(공간 울림) 효과를 걸기 위해 시스템 오디오를 읽습니다. 소리는 저장하거나 전송하지 않습니다.</string>
</dict>
</plist>
PLIST

# 로컬 실행용 애드혹 서명 (시스템 오디오 권한이 이 서명에 묶인다)
codesign --force --sign - "$APP"

echo "완료: $APP"
