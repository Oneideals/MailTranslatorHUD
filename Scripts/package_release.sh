#!/bin/bash
set -e

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

VERSION="${1:-v1.1.0}"
APP_NAME="MailTranslatorHUD"
APP_BUNDLE="$PROJECT_DIR/$APP_NAME.app"
DMG_NAME="${APP_NAME}-${VERSION}.dmg"
ZIP_NAME="${APP_NAME}-${VERSION}.zip"
TEMP_DMG_DIR="$PROJECT_DIR/dmg_temp"

echo "🔨 1. 确保最新 Release 编译与签名..."
./Scripts/build_app.sh

echo "📦 2. 制作 DMG 镜像 ($DMG_NAME)..."
rm -rf "$TEMP_DMG_DIR" "$DMG_NAME" "$ZIP_NAME"
mkdir -p "$TEMP_DMG_DIR"

cp -R "$APP_BUNDLE" "$TEMP_DMG_DIR/"
ln -s /Applications "$TEMP_DMG_DIR/Applications"

hdiutil create -volname "$APP_NAME" \
  -srcfolder "$TEMP_DMG_DIR" \
  -ov -format UDZO \
  "$DMG_NAME"

rm -rf "$TEMP_DMG_DIR"

echo "🗜️ 3. 制作 ZIP 归档 ($ZIP_NAME)..."
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_NAME"

echo "🔑 4. 生成 SHA256 校验和..."
shasum -a 256 "$DMG_NAME" "$ZIP_NAME"

echo "✅ 打包完成！"
ls -lh "$DMG_NAME" "$ZIP_NAME"
