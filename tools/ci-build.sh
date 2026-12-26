#!/bin/bash
# CI 专用：跑仓库自带的 roothide.sh（Apple 工具链 → 真 arm64e）→ 终审 → 哈希。本机不用。
#
# 打包是 theos 自带的 dm.pl（Perl），非 root 下自动写 root:wheel 属主（与上游发布的包一致），
# 所以不需要 dpkg-deb，也不需要属主归一；gmake 用系统自带 GNU make 3.81（theos 明确支持）。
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
export PATH="$PWD/tools/ci-shims:$PATH"
if [ "${POX_USE_SHIM:-}" = 1 ]; then
    echo "== route: fallback（manual-build.sh 冒充 xcodebuild）"
    export PATH="$PWD/tools/xcodebuild-shim:$PATH"
else
    echo "== route: xcodebuild"
fi
bash ./roothide.sh 2>&1 | tee build.log

echo "== audit"
deb="$(ls packages/*.deb | head -1)"
POX_EXPECT_ARCH=iphoneos-arm64e POX_EXPECT_VERSION="$expected_version" \
    python3 -I tools/audit-deb.py "$deb"
( cd packages && shasum -a 256 ./*.deb > SHA256SUMS && cat SHA256SUMS )
rm -f build.log
