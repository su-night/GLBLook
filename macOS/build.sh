#!/bin/bash
# Build the host and both extensions for this Mac without an Xcode project.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
stage=$(mktemp -d "$PWD/.build/build.XXXXXXXX")
trap 'find "$stage" -depth -delete' EXIT
app="$stage/GLBLook.app"
output="$PWD/.build/GLBLook.app"
mkdir -p "$app/Contents/Resources"
plutil -lint Support/*.plist Support/*.entitlements

xcrun swift Support/Icon.swift "$stage/GLBLook.iconset"
iconutil -c icns "$stage/GLBLook.iconset" -o "$app/Contents/Resources/GLBLook.icns"

common=()
for file in Sources/*.swift; do
    case "$file" in
        Sources/App.swift|Sources/Preview.swift|Sources/Thumbnail.swift) continue ;;
    esac
    common+=("$file")
done

build_bundle() {
    local entry=$1 bundle=$2 name
    shift 2
    name=$(plutil -extract CFBundleExecutable raw "Support/$entry.plist")
    echo "正在构建 $name"
    mkdir -p "$bundle/Contents/MacOS"
    cp -X "Support/$entry.plist" "$bundle/Contents/Info.plist"
    xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
        -parse-as-library -O -whole-module-optimization -module-name "$name" \
        "$@" "${common[@]}" "Sources/$entry.swift" -o "$bundle/Contents/MacOS/$name"
    codesign --force --sign - --timestamp=none \
        --entitlements Support/GLBLook.entitlements "$bundle"
}

# The nested code must be signed before the host.
for entry in Preview Thumbnail; do
    build_bundle "$entry" "$app/Contents/PlugIns/GLBLook$entry.appex" \
        -application-extension -Xlinker -e -Xlinker _NSExtensionMain
done
build_bundle App "$app"
codesign --verify --strict --deep "$app"

if [[ -e "$output" || -L "$output" ]]; then
    if [[ -L "$output" || $(plutil -extract CFBundleIdentifier raw "$output/Contents/Info.plist") != local.sunight.GLBLook ]]; then
        echo "构建目标已被其他文件占用，保留原文件 $output" >&2
        exit 1
    fi
    mv "$output" "$stage/previous"
fi
mv "$app" "$output"
echo "已生成 $output"
