#!/bin/zsh
# Build "RunLog.app" (arm64) into build/ and zip it.
# Needs the Xcode Command Line Tools (xcode-select --install); full Xcode is not required.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --package-path app

APP="build/RunLog.app"
rm -rf "$APP" build/RunLog.zip
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web"
cp app/.build/release/RunLog "$APP/Contents/MacOS/"
cp app/Info.plist "$APP/Contents/"
[[ -f app/AppIcon.icns ]] && cp app/AppIcon.icns "$APP/Contents/Resources/"    # regenerate with: swift scripts/make-icon.swift
cp -R visualizer/index.html visualizer/app.js visualizer/data.js visualizer/vendor "$APP/Contents/Resources/web/"

# Ad-hoc signature: enough to run locally; another Mac needs "Open Anyway" once.
codesign --force --deep -s - "$APP"
ditto -c -k --keepParent "$APP" build/RunLog.zip
echo "Built $APP and build/RunLog.zip"
