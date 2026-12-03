#!/bin/zsh
# 编译 release 并组装 build/CodexSessionBar.app（菜单栏应用，ad-hoc 签名）
set -euo pipefail
cd "${0:A:h}/.."

swift build -c release
APP=build/CodexSessionBar.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/CodexSessionBar "$APP/Contents/MacOS/"
cp Resources/bar.js "$APP/Contents/Resources/"
cp Resources/Info.plist "$APP/Contents/"
codesign --force --sign - "$APP"
echo "已生成 $PWD/$APP"
