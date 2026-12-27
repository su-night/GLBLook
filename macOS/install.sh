#!/bin/bash
# Install a completed build into this user's Applications folder only.
set -euo pipefail
cd "$(dirname "$0")"
src="$PWD/.build/GLBLook.app"
dst="$HOME/Applications/GLBLook.app"
bundle_id=local.sunight.GLBLook
register=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

is_glblook() {
    [[ -d "$1" && ! -L "$1" && $(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist" 2>/dev/null) == "$bundle_id" ]]
}

if ! is_glblook "$src"; then
    echo "未找到 GLBLook 构建，请先执行 ./build.sh" >&2
    exit 1
fi
codesign --verify --strict --deep "$src"
if [[ -e "$dst" || -L "$dst" ]] && ! is_glblook "$dst"; then
    echo "安装目录已被其他文件占用，保留原文件 $dst" >&2
    exit 1
fi

mkdir -p "$HOME/Applications"
stage=$(mktemp -d "$HOME/Applications/.glblook.XXXXXXXX")
cleanup() {
    # Restore a previous version if the rename of the new bundle failed.
    if [[ -d "$stage/previous" && ! -e "$dst" ]]; then
        mv "$stage/previous" "$dst" || return 1
    fi
    find "$stage" -depth -delete
}
trap cleanup EXIT
ditto "$src" "$stage/new"
codesign --verify --strict --deep "$stage/new"
if [[ -d "$dst" ]]; then mv "$dst" "$stage/previous"; fi
mv "$stage/new" "$dst"

"$register" -f "$dst"
for entry in Preview Thumbnail; do
    pluginkit -a "$dst/Contents/PlugIns/GLBLook$entry.appex"
    pluginkit -e use -i "$bundle_id.$entry"
    pluginkit -m -v -i "$bundle_id.$entry"
done
echo "已安装 $dst"
echo "在访达中选中 .glb 文件，按空格键预览。"
