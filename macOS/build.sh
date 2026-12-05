#!/bin/bash
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
app_dir="$source_dir/../WarehouseOperator.app"
cache_dir="$(mktemp -d)"
trap 'rm -rf "$cache_dir"' EXIT
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
cp "$source_dir/WarehouseIcon.icns" "$app_dir/Contents/Resources/WarehouseIcon.icns"
plutil -lint "$source_dir/Info.plist"
cp "$source_dir/Info.plist" "$app_dir/Contents/Info.plist"
xcrun swiftc -parse-as-library -module-cache-path "$cache_dir" \
    "$source_dir/Operator.swift" -o "$app_dir/Contents/MacOS/WarehouseOperator"
printf '%s\n' "$app_dir"
