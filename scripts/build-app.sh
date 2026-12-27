#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${PORTGLIDE_BUILD_DIR:-${ROOT_DIR}/build}"
SWIFT_BUILD_DIR="${PORTGLIDE_SWIFT_BUILD_DIR:-${ROOT_DIR}/.build}"
APP_DIR="${BUILD_DIR}/PortGlide.app"
CONTENTS="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
EXECUTABLE_PATH="${MACOS_DIR}/PortGlide"
SYSTEM_PROXY_STATE="${HOME}/Library/Application Support/PortGlide/system-proxy.json"

running_pids() {
    /bin/ps -axo pid=,args= | /usr/bin/awk -v executable="${EXECUTABLE_PATH}" '
        {
            pid = $1
            $1 = ""
            sub(/^[[:space:]]+/, "", $0)
            if ($0 == executable) {
                print pid
            }
        }
    '
}

cd "${ROOT_DIR}"
echo "Собираю PortGlide…"
SWIFT_ARGS=(--build-system native --scratch-path "${SWIFT_BUILD_DIR}")
if [ -n "${PORTGLIDE_SDK:-}" ]; then
    SWIFT_ARGS+=(--sdk "${PORTGLIDE_SDK}")
elif [[ "$(xcode-select -p)" == */CommandLineTools && "$(xcrun --show-sdk-version)" == 27.* ]]; then
    # The standalone 27.x tools omit the SwiftUI State macro plug-in.
    COMPAT_SDK="$(xcode-select -p)/SDKs/MacOSX26.sdk"
    if [ -d "${COMPAT_SDK}" ]; then SWIFT_ARGS+=(--sdk "${COMPAT_SDK}"); fi
fi
swift build "${SWIFT_ARGS[@]}" -c release

# Never overwrite the executable while macOS is running its signed pages.
RUNNING_PIDS="$(running_pids)"
if [ -n "${RUNNING_PIDS}" ]; then
    if [ -f "${SYSTEM_PROXY_STATE}" ]; then
        echo "Системный proxy активен. Выключите его в PortGlide перед обновлением." >&2
        exit 1
    fi
    /bin/kill ${RUNNING_PIDS} 2>/dev/null || true
    for _ in $(seq 1 20); do
        [ -z "$(running_pids)" ] && break
        sleep 0.1
    done
    if [ -n "$(running_pids)" ]; then
        echo "Не удалось завершить старый PortGlide. Обновление остановлено." >&2
        exit 1
    fi
fi

# Recreate the generated bundle so Finder/iCloud extended attributes from a
# previous build cannot invalidate code signing.
rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}"
cp "${SWIFT_BUILD_DIR}/release/PortGlide" "${EXECUTABLE_PATH}"
mkdir -p "${CONTENTS}/Resources"
cp "${ROOT_DIR}/scripts/portglide-proxy" "${ROOT_DIR}/scripts/portglide-vpn-relay" "${ROOT_DIR}/scripts/portglide_desktop.py" "${ROOT_DIR}/scripts/portglide_peer.py" "${CONTENTS}/Resources/"
cp "${ROOT_DIR}/scripts/discord_voice.py" "${ROOT_DIR}/scripts/discord_route.py" "${ROOT_DIR}/scripts/discord_relay.py" "${CONTENTS}/Resources/"
cp "${ROOT_DIR}/Assets/PortGlide.icns" "${CONTENTS}/Resources/PortGlide.icns"

cat > "${CONTENTS}/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDisplayName</key>
    <string>PortGlide</string>
    <key>CFBundleExecutable</key>
    <string>PortGlide</string>
    <key>CFBundleIdentifier</key>
    <string>io.portglide.macos</string>
    <key>CFBundleName</key>
    <string>PortGlide</string>
    <key>CFBundleIconFile</key>
    <string>PortGlide</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.4.0</string>
    <key>CFBundleVersion</key>
    <string>8</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

chmod +x "${EXECUTABLE_PATH}"
/usr/bin/xattr -cr "${APP_DIR}"
/usr/bin/codesign --force --options runtime --sign "${PORTGLIDE_SIGN_IDENTITY:--}" "${APP_DIR}"
/usr/bin/codesign --verify --deep --strict "${APP_DIR}"
if [ "${PORTGLIDE_SKIP_OPEN:-0}" != 1 ]; then
    open "${APP_DIR}"
fi
