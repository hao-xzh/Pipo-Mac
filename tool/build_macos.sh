#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
if ! xcrun --sdk macosx metal -v >/dev/null 2>&1; then
  echo '请在 Xcode 中安装 Metal Toolchain，或运行 xcodebuild -downloadComponent MetalToolchain。' >&2
  exit 1
fi
flutter pub get --enforce-lockfile
bash tool/build_native.sh
export XCODE_XCCONFIG_FILE="$root/tool/arm64.xcconfig"
flutter build macos --profile --no-pub
app="$root/build/macos/Build/Products/Profile/Pipo.app"
# Some incremental builds replace the Flutter framework after the local
# signature is generated. Re-seal only this project's ad-hoc bundle.
if ! codesign --verify --deep --strict "$app" 2>/dev/null; then
  if ! codesign -dv "$app" 2>&1 | grep -q '^Signature=adhoc$'; then
    echo '请检查 Xcode 签名配置。脚本只处理本地临时签名。' >&2
    exit 1
  fi
  codesign --verify --deep --strict "$app/Contents/Frameworks/App.framework"
  codesign --force --sign - --timestamp=none --preserve-metadata=entitlements "$app"
fi
codesign --verify --deep --strict "$app"
printf '构建完成，打开方式为\nopen "%s"\n' "$app"
