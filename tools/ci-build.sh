#!/bin/bash
# CI 专用：跑仓库自带的 roothide.sh（Xcode 工具链 → 真 arm64e）→ 属主归一 → 终审 → 哈希。本机不用。
#
# 属主归一：runner 上没有 fakeroot，theos 打出来的 deb 文件属主是构建者 uid 而不是 root:wheel
# （上游发布的包是 root/wheel）→ 解包重打，只改属主，内容不动。
#
# POX_USE_SHIM=1：备用路线——把 tools/xcodebuild-shim 挂到 PATH 前面冒充 xcodebuild，
# roothide.sh 原样运行，只是编译那一步换成 tools/manual-build.sh（Apple clang 手工编译，Xcode 26 可用）。
#
# 用法: ci-build.sh          （环境变量 THEOS 缺省 $HOME/theos）
set -euo pipefail

cd "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/.."
export THEOS="${THEOS:-$HOME/theos}"
expected_version="$(grep -m1 '^Version:' control | cut -d ' ' -f2- | tr -d '\r')"

echo "== Xcode"; xcodebuild -version 2>&1 | head -2
echo "== theos"; grep url "$THEOS/.git/config" || true
if [ "${POX_USE_SHIM:-}" = 1 ]; then
    echo "== route: fallback（manual-build.sh 冒充 xcodebuild）"
    export PATH="$PWD/tools/xcodebuild-shim:$PATH"
else
    echo "== route: xcodebuild"
fi
bash ./roothide.sh 2>&1 | tee build.log

echo "== normalize owner"
raw="$(ls packages/*.deb | head -1)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/x"
dpkg-deb -R "$raw" "$work/x"
fixed="$work/$(basename "$raw")"
dpkg-deb -b --root-owner-group -Zgzip "$work/x" "$fixed"
cp "$fixed" packages/

echo "== audit"
POX_EXPECT_ARCH=iphoneos-arm64e POX_EXPECT_VERSION="$expected_version" bash tools/audit-deb.sh "$raw"
( cd packages && shasum -a 256 ./*.deb > SHA256SUMS && cat SHA256SUMS )
rm -f build.log
