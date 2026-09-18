#!/bin/bash
set -e

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

APP_NAME="MailTranslatorHUD"
BUILD_DIR="$PROJECT_DIR/.build/release"
APP_BUNDLE="$PROJECT_DIR/$APP_NAME.app"

# 自动适配与修复 macOS CommandLineTools SDK 环境
if [ -z "$SDKROOT" ] && [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
fi

echo "🔨 正在编译 Swift Release 二进制..."
swift build -c release

echo "📦 正在创建 macOS App Bundle: $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp "$BUILD_DIR/$APP_NAME" "$APP_BUNDLE/Contents/MacOS/"
cp "$PROJECT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/"

echo "✍️ 执行本地临时代码签名..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "✅ 打包完成！已生成: $APP_BUNDLE"
echo "🚀 可直接在 Finder 中双击运行，或执行: open '$APP_BUNDLE'"
