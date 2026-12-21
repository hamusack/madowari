#!/bin/bash
set -euo pipefail

project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd -- "$project_dir"

ad_hoc=false
if [[ "${1:-}" == "--ad-hoc" ]]; then
    ad_hoc=true
    shift
fi

identity=-
if "$ad_hoc"; then
    echo "Signing ad hoc (--ad-hoc)."
else
    if ! identity_list="$(security find-identity -v -p codesigning)"; then
        echo "Apple Development の署名IDを確認できませんでした。既存のアプリはそのままです。" >&2
        exit 1
    fi
    identities=()
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+\"Apple\ Development([:\"]|$) ]]; then
            identities+=("${BASH_REMATCH[1]}")
        fi
    done <<< "$identity_list"
    if [[ "${#identities[@]}" -ne 1 ]]; then
        echo "有効な Apple Development の署名IDが1件必要です（検出 ${#identities[@]} 件）。既存のアプリはそのままです。" >&2
        exit 1
    fi
    identity="${identities[0]}"
    echo "Signing with the single Apple Development identity."
fi

swift build --configuration release --product MadoWari "$@"
binary_dir="$(swift build --configuration release --show-bin-path "$@")"

assemble() {
    mkdir -p "$1/Contents/MacOS"
    install -m 755 "$binary_dir/MadoWari" "$1/Contents/MacOS/MadoWari"
    install -m 644 "$project_dir/scripts/Info.plist" "$1/Contents/Info.plist"
}

mkdir -p build
staging="$(mktemp -d "$project_dir/build/.madowari.XXXXXX")"
trap 'rm -rf -- "$staging"' EXIT
candidate="$staging/MadoWari.app"
assemble "$candidate"
if ! codesign --force --sign "$identity" "$candidate"; then
    echo "MadoWari の署名に失敗しました。既存のアプリはそのままです。" >&2
    exit 1
fi
if ! codesign --verify --strict --verbose=2 "$candidate"; then
    echo "MadoWari の署名を検証できませんでした。既存のアプリはそのままです。" >&2
    exit 1
fi

bundle="$project_dir/build/MadoWari.app"
backup="$staging/previous.app"
if [[ -e "$bundle" || -L "$bundle" ]]; then
    mv -- "$bundle" "$backup"
fi
if ! mv -- "$candidate" "$bundle"; then
    if [[ -e "$backup" || -L "$backup" ]]; then
        mv -- "$backup" "$bundle" || trap - EXIT
    fi
    exit 1
fi
echo "Verified build/MadoWari.app"
