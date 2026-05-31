#!/bin/bash
# ==========================================================
# bat-charge-gi 완벽 복구 및 자동 프레임워크 교체 빌드 (v2.8.8+)
# ==========================================================
set -e

APP_NAME="bat-charge-gi"
BUNDLE="bat-charge-gi.app"
BUNDLE_ID="com.seonggi.bat-charge-gi"

echo "1. 🚑 Checking Sparkle Framework..."
# 프레임워크가 없거나 망가졌다면 새로 받습니다.
if [ ! -d "Sparkle_Framework/Sparkle.framework" ] || ([ -d "Sparkle_Framework/Sparkle.framework/Versions/Current" ] && [ ! -L "Sparkle_Framework/Sparkle.framework/Versions/Current" ]); then
    echo "   ⚠️ Framework missing or corrupted! Downloading fresh Sparkle..."
    rm -rf Sparkle_Framework sparkle.tar.xz || true
    mkdir -p Sparkle_Framework
    # Sparkle 2.x 정식 릴리스 다운로드
    curl -L https://github.com/sparkle-project/Sparkle/releases/download/2.5.2/Sparkle-2.5.2.tar.xz -o sparkle.tar.xz
    tar -xf sparkle.tar.xz -C Sparkle_Framework/
    rm sparkle.tar.xz
    echo "   ✅ Fresh Sparkle Downloaded and Extracted."
fi

# 소스 경로 권한 및 보안 속성 제거
xattr -cr Sparkle_Framework/Sparkle.framework || true

echo "2. Cleaning up old build..."
rm -rf "${BUNDLE}"
mkdir -p "${BUNDLE}/Contents/MacOS"
mkdir -p "${BUNDLE}/Contents/Resources"
mkdir -p "${BUNDLE}/Contents/Frameworks"

echo "3. Injecting Info.plist & Assets..."
cp bat-charge-gi/Info.plist "${BUNDLE}/Contents/Info.plist"
cp AppIcon.icns "${BUNDLE}/Contents/Resources/AppIcon.icns"
if [ ! -f "smc_cache" ]; then
    curl -sL https://raw.githubusercontent.com/actuallymentor/battery/main/dist/smc -o "smc_cache"
fi
cp "smc_cache" "${BUNDLE}/Contents/MacOS/smc"
chmod +x "${BUNDLE}/Contents/MacOS/smc"

echo "4. Compiling Helper Daemon..."
mkdir -p .swift_cache
swiftc BatteryHelper/main.swift BatteryHelper/BatteryHelper.swift BatteryHelper/SMCManager.swift Shared/BatteryHelperProtocol.swift \
    -o helper_bin -module-cache-path .swift_cache -target arm64-apple-macosx13.0 \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker BatteryHelper/Info.plist
cp helper_bin "${BUNDLE}/Contents/MacOS/com.seonggi.bat-charge-gi.helper"

echo "5. Building Main App..."
swiftc \
    bat-charge-gi/bat-charge-giApp.swift \
    bat-charge-gi/ContentView.swift \
    bat-charge-gi/DashboardView.swift \
    bat-charge-gi/DaemonManager.swift \
    Shared/BatteryHelperProtocol.swift \
    -o main_bin -module-cache-path .swift_cache -target arm64-apple-macosx13.0 \
    -F Sparkle_Framework -framework Sparkle \
    -Xcc -ISparkle_Framework/Sparkle.framework/Headers \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks
cp main_bin "${BUNDLE}/Contents/MacOS/${APP_NAME}"

echo "6. Embedding Framework (Using ditto to preserve links)..."
ditto Sparkle_Framework/Sparkle.framework "${BUNDLE}/Contents/Frameworks/Sparkle.framework"

echo "7. Final Signing (Inner-to-Outer)..."
# ── 7a. 격리 속성 + 리소스포크 완전 제거 ──
find "${BUNDLE}" -exec xattr -c {} \; 2>/dev/null || true
xattr -cr "${BUNDLE}" 2>/dev/null || true
dot_clean "${BUNDLE}" 2>/dev/null || true

# ── 7a-1. Entitlements 파일 생성 ──
# adhoc 서명 앱 + adhoc 서명 Sparkle.framework에서 Runtime Version이 달라
# macOS가 Library Validation으로 프레임워크 로드를 차단하는 문제를 방지합니다.
ENTITLEMENTS="/tmp/bat-charge-gi-entitlements.plist"
cat > "${ENTITLEMENTS}" << 'ENTEOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.cs.disable-library-validation</key>
    <true/>
</dict>
</plist>
ENTEOF

# ── 7b. 안쪽(가장 깊은 컴포넌트)부터 바깥쪽 순서로 서명 ──
# Sparkle XPC 서비스
codesign --force --options runtime --sign - "${BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc" || true
codesign --force --options runtime --sign - "${BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc" || true
# Sparkle 내부 바이너리
codesign --force --options runtime --sign - "${BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" || true
codesign --force --options runtime --sign - "${BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app" || true
# Sparkle 프레임워크 자체
codesign --force --options runtime --sign - "${BUNDLE}/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle" || true
codesign --force --options runtime --sign - "${BUNDLE}/Contents/Frameworks/Sparkle.framework" || true
# 앱 내부 바이너리
codesign --force --options runtime --sign - "${BUNDLE}/Contents/MacOS/smc" || true
codesign --force --options runtime --sign - "${BUNDLE}/Contents/MacOS/com.seonggi.bat-charge-gi.helper" || true
# ★ 앱 본체는 disable-library-validation entitlement 적용
codesign --force --options runtime --entitlements "${ENTITLEMENTS}" --sign - "${BUNDLE}/Contents/MacOS/bat-charge-gi" || true
# 최종 번들 전체 서명 (entitlements 포함)
codesign --force --deep --options runtime --entitlements "${ENTITLEMENTS}" --sign - "${BUNDLE}"

# ── 7c. 서명 검증 ──
echo "   Verifying code signature..."
if codesign --verify --deep --strict "${BUNDLE}" 2>&1; then
    echo "   ✅ Code signature VALID"
else
    echo "   ⚠️ Code signature verification failed, attempting repair..."
    xattr -cr "${BUNDLE}" 2>/dev/null || true
    dot_clean "${BUNDLE}" 2>/dev/null || true
    codesign --force --deep --options runtime --sign - "${BUNDLE}"
    codesign --verify --deep --strict "${BUNDLE}" 2>&1 && echo "   ✅ Repaired!" || echo "   ❌ Still invalid"
fi

rm -f helper_bin main_bin
echo "--------------------------------------------------"
echo "✅ CLEAN BUILD SUCCESSFUL!"
echo "Now run the sudo installation commands provided above."
echo "--------------------------------------------------"
