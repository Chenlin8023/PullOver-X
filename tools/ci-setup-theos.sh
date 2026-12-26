#!/bin/bash
# CI 专用：在 GitHub macOS runner 上装 theos + AltList 头与桩。本机构建不要用这个脚本。
#
# 为什么不能用上游 theos：
#   1) 上游 theos 没有 roothide 打包模块（vendor/mod 下只有 rootless），也没有 roothide 版的
#      libsubstrate / libroothide 桩（install name 带 @loader_path/.jbroot）；
#      工程的 RootHide 配置按 $(THEOS_ROOT)/vendor/lib/iphone/roothide 找它们 → 必须用 roothide/theos。
#   2) AltList（com.opa334.altlist，设置面板链接的框架）不在任何 theos 发行版里——上游作者是手工放进
#      theos 的。这里从 AltList 仓库拷公开头文件，并用 tools/AltList.tbd 当链接桩
#      （只含设置面板实际引用的两个符号：类 + 元类）。
#
# 用法: ci-setup-theos.sh <theos 安装目录>
set -euo pipefail

theos="$1"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

for attempt in 1 2 3; do
    if git clone --depth 1 --recursive https://github.com/roothide/theos.git "$theos"; then
        break
    fi
    rm -rf "$theos"
    echo "theos clone attempt $attempt failed; retrying in 30s"
    sleep 30
    [ "$attempt" = 3 ] && exit 1
done
[[ -x "$theos/bin/logos.pl" ]] || { echo "theos clone incomplete"; exit 1; }

altlist_src="$(mktemp -d)/AltList"
git clone --depth 1 https://github.com/opa334/AltList.git "$altlist_src"
mkdir -p "$theos/vendor/include/AltList" "$theos/lib/iphone/roothide/AltList.framework"
cp "$altlist_src"/*.h "$theos/vendor/include/AltList/"
cp "$here/AltList.tbd" "$theos/lib/iphone/roothide/AltList.framework/AltList.tbd"

# 自检：缺任何一项，xcodebuild 会以更难懂的方式失败。
for must in \
    vendor/mod/roothide/package/deb.mk \
    vendor/include/roothide.h \
    vendor/lib/iphone/roothide/libsubstrate.tbd \
    vendor/lib/iphone/roothide/libroothide.tbd \
    lib/iphone/roothide/AltList.framework/AltList.tbd \
    vendor/include/AltList/ATLApplicationListMultiSelectionController.h
do
    [[ -e "$theos/$must" ]] || { echo "theos 缺少 $must"; exit 1; }
done
echo "theos ready at $theos"
