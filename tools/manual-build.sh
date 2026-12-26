#!/bin/bash
# CI 备用路线：不经 xcodebuild，直接用 Apple 官方 clang（xcrun）把工程编成同样三个产物。
#
# 什么时候用：xcode-27 镜像抢不到机器，只能拿到只带 Xcode 26 的镜像（macos-15-intel）。
# 为什么能这么干：工程文件是 Xcode 27.2 的新格式、旧 Xcode 打不开，但编译 / 链接只需要
#   「文件表 + 构建设置」——文件表从 project.xcproj 的 target-membership 读（project-files.py），
#   构建参数按工程的 build-settings 还原。arm64e 的认证指针（isa / 类指针）由 Apple 链接器原生生成，
#   不依赖 xcodebuild；产物照样过 audit-isa.py 终审。
#
# 用法: manual-build.sh <输出目录>     环境变量 THEOS 缺省 $HOME/theos；需要完整 Xcode。
#   调试钩子（本机空跑用）：POX_CLANG / POX_SDK / POX_LIPO / POX_ARCHS / POX_EXTRA_CFLAGS / POX_EXTRA_LDFLAGS
# 兼容 macOS 自带 bash 3.2。
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/.."
out="${1:?usage: manual-build.sh <output dir>}"
theos="${THEOS:-$HOME/theos}"
project="$root/PullOverX.xcodeproj/project.xcproj"
read -r -a clang <<< "${POX_CLANG:-xcrun clang}"   # 数组：命令本身可能带参数（xcrun clang）
read -r -a lipo <<< "${POX_LIPO:-xcrun lipo}"
sdk="${POX_SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}"
read -r -a archs <<< "${POX_ARCHS:-arm64 arm64e}"
read -r -a extra_cflags <<< "${POX_EXTRA_CFLAGS:-}"
read -r -a extra_ldflags <<< "${POX_EXTRA_LDFLAGS:-}"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/pox-build.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT

# 与工程 build-settings（RootHide 配置）一一对应。
# 用 -target <arch>-apple-ios<min> 而不是 -arch + -miphoneos-version-min：两者在 Apple clang 上等价，
# 但 WSL 里的 tc19 是 Linux 宿主的 clang，不给 -target 会按 x86_64-linux 编。
deployment=15.0
lib_dir="$theos/vendor/lib/iphone/roothide"
marketing_version="$(grep -o '"MARKETING_VERSION": *"[^"]*"' "$project" | head -1 | sed 's/.*: *"//; s/"$//')"
cflags=(-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1 -fobjc-arc -fmodules -Os
        -fvisibility=hidden -fvisibility-inlines-hidden
        -isysroot "$sdk" -miphoneos-version-min="$deployment" -I"$theos/vendor/include" -F"$lib_dir")
# xcodebuild 靠 headermap 让各源码目录的头文件互相可见，直接调 clang 得逐目录加 -I
for dir in $(python3 -I "$root/tools/project-files.py" "$project" --dirs); do
    cflags+=("-I$root/$dir")
done

files() { python3 -I "$root/tools/project-files.py" "$project" "$1" | tr '\n' ' '; }

# compile <target> <arch> <sources...> → 对象清单写到 $tmp/<target>.<arch>
compile() {
    local target="$1" arch="$2"
    shift 2
    : > "$tmp/$target.$arch"
    mkdir -p "$tmp/obj/$target/$arch"
    local src obj std
    for src in "$@"; do
        obj="$tmp/obj/$target/$arch/${src//\//__}.o"
        case "$src" in
            *.mm) std=gnu++17 ;;   # 语言按扩展名（.m / .mm）识别，C++ 标准按工程设置
            *)    std=gnu17  ;;
        esac
        "${clang[@]}" -target "$arch-apple-ios$deployment" -std="$std" "${cflags[@]}" ${extra_cflags[@]+"${extra_cflags[@]}"} \
            -c "$root/$src" -o "$obj"
        echo "$obj" >> "$tmp/$target.$arch"
    done
}

# link <target> <product-relative-path> <kind: dynamiclib|bundle> <install_name or -> <ldflags...>
#   kind 必须是 clang 驱动层的旗标（-dynamiclib / -bundle）；ld64 的 -dylib 驱动不认，
#   会退化成可执行文件链接然后报缺 _main（2026-12-26 fallback-intel 首轮实锤）。
#   只喂 .o 时 clang 驱动不知道里面有 ObjC / C++，不会自动带 -lobjc / -lc++（xcodebuild 会）→ 显式给；
#   -Wl,-dead_strip_dylibs 会把没用到的框架 / 库从依赖里去掉，和上游产物一致。
link() {
    local target="$1" product="$2" kind="$3" install_name="$4"
    shift 4
    local name_flags=()
    [[ "$install_name" == "-" ]] || name_flags=(-Wl,-install_name,"$install_name")
    local arch slices=()
    for arch in "${archs[@]}"; do
        mkdir -p "$tmp/out/$arch/$(dirname "$product")"
        "${clang[@]}" -target "$arch-apple-ios$deployment" -isysroot "$sdk" \
            "-$kind" -Wl,-dead_strip_dylibs -undefined dynamic_lookup -L"$lib_dir" -F"$lib_dir" \
            "$@" ${name_flags[@]+"${name_flags[@]}"} ${extra_ldflags[@]+"${extra_ldflags[@]}"} \
            -lobjc -lc++ \
            -framework Foundation -framework CoreFoundation -framework UIKit \
            -framework CoreGraphics -framework QuartzCore \
            "@$tmp/$target.$arch" -o "$tmp/out/$arch/$product"
    done
    mkdir -p "$out/$(dirname "$product")"
    for arch in "${archs[@]}"; do slices+=("$tmp/out/$arch/$product"); done
    "${lipo[@]}" -create "${slices[@]}" -output "$out/$product"
}

echo "== manual-build: clang=${clang[*]} sdk=$sdk archs=${archs[*]} theos=$theos"

read -r -a main_sources <<< "$(files PullOverX/compile-sources)"
read -r -a camera_sources <<< "$(files PullOverXCamera/compile-sources)"
read -r -a prefs_sources <<< "$(files PullOverXPreferences/compile-sources)"
printf 'PullOverX %d 个源文件，PullOverXCamera %d 个，PullOverXPreferences %d 个\n' \
    "${#main_sources[@]}" "${#camera_sources[@]}" "${#prefs_sources[@]}"

for arch in "${archs[@]}"; do
    compile PullOverX "$arch" "${main_sources[@]}"
    compile PullOverXCamera "$arch" "${camera_sources[@]}"
    compile PullOverXPreferences "$arch" "${prefs_sources[@]}"
done

link PullOverX PullOverX.dylib dynamiclib \
    '@loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/PullOverX.dylib' \
    -lsubstrate -lroothide
link PullOverXCamera PullOverXCamera.dylib dynamiclib \
    '@loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/PullOverXCamera.dylib' \
    -lsubstrate
link PullOverXPreferences PullOverXPreferences.bundle/PullOverXPreferences bundle - \
    -lroothide -F"$theos/lib/iphone/roothide" -framework AltList

# Info.plist 里的 $(...) / ${...} 本来由 xcodebuild 展开
sed -e "s/\\\${EXECUTABLE_NAME}/PullOverXPreferences/" \
    -e 's/\$(PRODUCT_BUNDLE_IDENTIFIER)/com.mlgm.pulloverx.preferences/' \
    -e "s/\\\$(MARKETING_VERSION)/$marketing_version/g" \
    -e "s/\\\$(CURRENT_PROJECT_VERSION)/$marketing_version/" \
    "$root/layout/Library/PreferenceBundles/PullOverXPreferences.bundle/Info.plist" \
    > "$out/PullOverXPreferences.bundle/Info.plist"
echo "== manual-build 完成：$out"
ls -l "$out" "$out/PullOverXPreferences.bundle"
