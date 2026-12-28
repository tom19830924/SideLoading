#!/bin/zsh
# Prepares the Python the app bundles for talking to a phone over USB.
#
# Not something you run by hand: build_app.sh, the Xcode build and CI all
# call it, and it exits immediately once the runtime is in place.
set -euo pipefail
cd "${0:A:h}/../App"

# A standalone CPython, pinned by URL and checksum. This is the same artifact
# uv would fetch; downloading it directly keeps uv — and Homebrew, which is how
# most people get uv — off the list of things you must install before building.
#
# This runtime exists only so the app can talk to a phone over USB. Re-signing
# is handled natively by ResignKit and needs none of it.
python_version="3.12.12"
release="20251014"
archive="cpython-${python_version}+${release}-aarch64-apple-darwin-install_only.tar.gz"
url="https://github.com/astral-sh/python-build-standalone/releases/download/${release}/${archive}"
checksum="6ceba34fe78802853a30bde6f303a0a54f71f6ab07a673da34e90c0aa06c786e"

[[ "$(/usr/bin/uname -m)" == arm64 ]] || {
    print -u2 "目前打包腳本支援 Apple Silicon Mac。"
    exit 1
}

if [[ ! -x .build/Runtime/bin/python3 ]]; then
    work="$(/usr/bin/mktemp -d /private/tmp/sideloading-runtime.XXXXXX)"
    trap '/bin/rm -rf "$work"' EXIT
    print "下載內附 Python ${python_version}…"
    /usr/bin/curl -fsSL -o "$work/$archive" "$url"
    actual="$(/usr/bin/shasum -a 256 "$work/$archive" | /usr/bin/cut -d' ' -f1)"
    [[ "$actual" == "$checksum" ]] || {
        print -u2 "下載內容的校驗碼不符，已中止。"
        print -u2 "  預期：$checksum"
        print -u2 "  實際：$actual"
        exit 1
    }
    /usr/bin/tar -xzf "$work/$archive" -C "$work"
    mkdir -p .build
    /bin/mv "$work/python" .build/Runtime
fi

# Hashes come from requirements-runtime.lock, so a compromised package index
# cannot change what ends up inside the signed app.
print "安裝固定版本的套件…"
.build/Runtime/bin/python3 -I -m pip install --quiet --disable-pip-version-check \
    --require-hashes --no-warn-script-location -r requirements-runtime.lock

print "完成：獨立 Python 與固定版本套件已準備在 App/.build/Runtime。"
