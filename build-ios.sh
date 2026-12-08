#!/usr/bin/env bash
set -euo pipefail

# QuarkBox v2.0.0 Native iOS / iPadOS Builder (macOS + Xcode 15+)
# Usage:
#   ./build-ios.sh              # Generate .xcodeproj & build unsigned .ipa (for AltStore / SideStore / TrollStore)
#   ./build-ios.sh --open       # Generate .xcodeproj and open in Xcode for direct USB iPhone/iPad signing

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "[QuarkBox iOS] 未检测到 xcodegen，正在尝试通过 Homebrew 安装…"
  if command -v brew >/dev/null 2>&1; then
    brew install xcodegen
  else
    echo "请先安装 XcodeGen: brew install xcodegen"
    exit 1
  fi
fi

echo "[QuarkBox iOS] 正在根据 project.yml 生成 QuarkBoxIOS.xcodeproj…"
xcodegen generate

if [[ "${1:-}" == "--open" ]]; then
  open QuarkBoxIOS.xcodeproj
  exit 0
fi

OUT_DIR="$SCRIPT_DIR/build"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/Payload"

echo "[QuarkBox iOS] 正在编译 iOS arm64 Release（免开发者证书未签名包，适配巨魔 TrollStore / AltStore / SideStore 自签）…"
xcodebuild \
  -project QuarkBoxIOS.xcodeproj \
  -scheme QuarkBoxIOS \
  -configuration Release \
  -sdk iphoneos \
  -arch arm64 \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CONFIGURATION_BUILD_DIR="$OUT_DIR/Release-iphoneos" \
  clean build

cp -R "$OUT_DIR/Release-iphoneos/QuarkBox.app" "$OUT_DIR/Payload/QuarkBox.app"
IPA_PATH="$OUT_DIR/QuarkBox-2.0.0-iOS-unsigned.ipa"
(cd "$OUT_DIR" && zip -qry "$IPA_PATH" Payload)

echo ""
echo "[QuarkBox iOS] 构建完成：$IPA_PATH"
echo "  - 巨魔 TrollStore：直接空投到 iPhone/iPad 永久安装"
echo "  - AltStore / SideStore / Sideloadly：导入 IPA 即可签名安装"
echo "  - Xcode 直连真机：运行 ./build-ios.sh --open 后在 Signing & Capabilities 选择你的 Apple ID 即可运行"
