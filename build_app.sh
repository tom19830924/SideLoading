#!/bin/zsh
set -euo pipefail

if [[ ! -d App/SideLoading.xcodeproj || ! -d CLI ]]; then
    print -u2 "請在 SideLoading 專案根目錄執行：./build_app.sh"
    exit 1
fi

if [[ ! -x App/.build/Runtime/bin/python3 ]]; then
    print -u2 "請先執行 ./App/setup_runtime.sh 準備內附執行環境。"
    exit 1
fi

build_root="$(/usr/bin/mktemp -d /private/tmp/sideloading-build.XXXXXX)"
build_log="$(/usr/bin/mktemp /private/tmp/sideloading-build-log.XXXXXX)"
staging_app=".SideLoading.app.staging"
output_app="SideLoading.app"

cleanup() {
    /bin/rm -rf "$build_root" "$build_log" "$staging_app"
}
trap cleanup EXIT

if ! /usr/bin/xcodebuild \
    -project App/SideLoading.xcodeproj \
    -scheme SideLoading \
    -configuration Release \
    -derivedDataPath "$build_root" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES \
    CODE_SIGN_IDENTITY=- \
    build >"$build_log" 2>&1; then
    print -u2 "建置失敗。以下是最後 60 行記錄："
    /usr/bin/tail -n 60 "$build_log" >&2
    exit 1
fi

built_app="$build_root/Build/Products/Release/SideLoading.app"
built_binary="$built_app/Contents/MacOS/SideLoading"

[[ -d "$built_app" ]] || { print -u2 "找不到建置完成的 SideLoading.app"; exit 1; }
for resource in device_backend.py device_cli.py Runtime/bin/python3 LICENSE; do
    [[ -f "$built_app/Contents/Resources/$resource" ]] || { print -u2 "建置產物缺少 $resource"; exit 1; }
done
/usr/bin/codesign --verify --deep --strict "$built_app"

architectures="$(/usr/bin/lipo -archs "$built_binary")"
[[ "$architectures" == "arm64" ]] || { print -u2 "建置產物不是 arm64-only：$architectures"; exit 1; }

if [[ -e "$output_app" && ! -d "$output_app" ]]; then
    print -u2 "$output_app 已存在但不是 App bundle，為保護檔案而停止。"
    exit 1
fi

/usr/bin/ditto "$built_app" "$staging_app"
/bin/rm -rf "$output_app"
/bin/mv "$staging_app" "$output_app"

# The command-line tool is a single compiled binary with no runtime of its own.
if ! /usr/bin/xcrun swift build --package-path CLI -c release --arch arm64 >"$build_log" 2>&1; then
    print -u2 "CLI 建置失敗。以下是最後 60 行記錄："
    /usr/bin/tail -n 60 "$build_log" >&2
    exit 1
fi
cli_binary="$(/usr/bin/xcrun swift build --package-path CLI -c release --arch arm64 --show-bin-path)/resign-ipa"
[[ -x "$cli_binary" ]] || { print -u2 "找不到建置完成的 resign-ipa"; exit 1; }

architectures="$(/usr/bin/lipo -archs "$cli_binary")"
[[ "$architectures" == "arm64" ]] || { print -u2 "CLI 不是 arm64-only：$architectures"; exit 1; }

# Nothing outside the system may be required at runtime.
if /usr/bin/otool -L "$cli_binary" | /usr/bin/grep -qvE '^\s|:$|/usr/lib/|/System/'; then
    print -u2 "CLI 連結了系統以外的函式庫："
    /usr/bin/otool -L "$cli_binary" >&2
    exit 1
fi

mkdir -p dist/SideLoadingCLI
/bin/cp "$cli_binary" dist/SideLoadingCLI/resign-ipa
/bin/chmod 755 dist/SideLoadingCLI/resign-ipa
/bin/cp README.md dist/SideLoadingCLI/README.md
/bin/cp LICENSE dist/SideLoadingCLI/LICENSE

print "完成：$output_app 與 dist/SideLoadingCLI（Apple Silicon / Release）"
