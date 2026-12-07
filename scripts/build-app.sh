#!/bin/zsh
# Build "RunLog.app" (universal: Apple silicon + Intel) into build/ and zip it.
# Needs the Xcode Command Line Tools (xcode-select --install); full Xcode is not required.
set -euo pipefail
cd "$(dirname "$0")/.."

# Universal: Apple silicon and Intel (e.g. an iMac 2019), built one after the other and joined with lipo.
swift build -c release --package-path app --arch arm64
swift build -c release --package-path app --arch x86_64
ARM=$(swift build -c release --package-path app --arch arm64 --show-bin-path)
X86=$(swift build -c release --package-path app --arch x86_64 --show-bin-path)

APP="build/RunLog.app"
rm -rf "$APP" build/RunLog.zip
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web"
lipo -create "$ARM/RunLog" "$X86/RunLog" -output "$APP/Contents/MacOS/RunLog"
cp app/Info.plist "$APP/Contents/"
[[ -f app/AppIcon.icns ]] && cp app/AppIcon.icns "$APP/Contents/Resources/"    # regenerate with: swift scripts/make-icon.swift
cp -R visualizer/index.html visualizer/app.js visualizer/data.js visualizer/vendor "$APP/Contents/Resources/web/"

# Ad-hoc signature: enough to run locally; another Mac needs "Open Anyway" once.
codesign --force --deep -s - "$APP"
ditto -c -k --keepParent "$APP" build/RunLog.zip
echo "Built $APP and build/RunLog.zip"
