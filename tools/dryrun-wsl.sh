#!/bin/bash
# 本机空跑 manual-build.sh：在 WSL 里用 tc19 clang + iPhoneOS16.5 SDK 走一遍编译 / 链接 / lipo。
# 只验证「文件表 + 参数 + 链接」这条管线通不通，产物不能上机（tc19 缺 Apple 私有 PAC 代码生成，硬规则 8）。
# 用法（Git Bash）：MSYS_NO_PATHCONV=1 wsl -d Ubuntu-22.04 -- bash /mnt/d/WorkBudy/iOS-Tweaks/PullOverX-Enhance/tools/dryrun-wsl.sh
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
theos_real="${THEOS_REAL:-$HOME/theos}"
altlist_headers="${ALTLIST_HEADERS:?需要 AltList 头目录（analysis\pulloverx-2.0.1\_altlist-headers）}"
tc="$HOME/tc19/linux/iphone/bin"
stub="$HOME/.cache/pox-dryrun"
rm -rf "$stub"; mkdir -p "$stub/theos/vendor/lib/iphone/roothide" "$stub/theos/lib/iphone/roothide/AltList.framework" \
    "$stub/theos/vendor/include/AltList" "$stub/out"

# 假 theos：include 目录逐项软链到真 theos，再补 AltList 头 / roothide.h 空壳
for entry in "$theos_real"/vendor/include/*; do ln -s "$entry" "$stub/theos/vendor/include/$(basename "$entry")"; done
cp "$altlist_headers"/*.h "$stub/theos/vendor/include/AltList/"
cp "$root/tools/syntax-stubs/roothide.h" "$stub/theos/vendor/include/roothide.h"
cp "$theos_real/vendor/lib/iphone/rootless/libsubstrate.tbd" "$stub/theos/vendor/lib/iphone/roothide/libsubstrate.tbd"
ln -s "$theos_real/vendor/lib/iphone/rootless/CydiaSubstrate.framework" "$stub/theos/vendor/lib/iphone/roothide/CydiaSubstrate.framework"
cat > "$stub/theos/vendor/lib/iphone/roothide/libroothide.tbd" <<'TBD'
---
archs:           [ arm64, arm64e ]
platform:        ios
install-name:    '@loader_path/.jbroot/usr/lib/libroothide.dylib'
current-version: 0.0.0
compatibility-version: 0.0.0
exports:
  - archs:            [ arm64, arm64e ]
    symbols:          [ _jbrand, _jbroot ]
...
TBD
cp "$root/tools/AltList.tbd" "$stub/theos/lib/iphone/roothide/AltList.framework/AltList.tbd"

# 16.5 SDK 没有 iOS 26 的 UIGlassEffect / UICornerConfiguration，空跑时给个空壳（真 CI 用 Xcode 26 的 SDK，不需要）
cat > "$stub/uikit26.h" <<'H'
#import <UIKit/UIKit.h>
typedef NS_ENUM(NSInteger, UIGlassEffectStyle) { UIGlassEffectStyleRegular };
@interface UIGlassEffect : UIVisualEffect
+ (instancetype)effectWithStyle:(UIGlassEffectStyle)style;
@end
@interface UICornerRadius : NSObject
+ (instancetype)fixedRadius:(CGFloat)radius;
@end
@interface UICornerConfiguration : NSObject
+ (instancetype)configurationWithUniformRadius:(UICornerRadius *)radius;
@end
@interface UIVisualEffectView (POXDryRun)
@property (nonatomic, strong) UICornerConfiguration *cornerConfiguration;
@end
H

# POX_CLANG 故意给成「两个词」，和 CI 上的缺省值 "xcrun clang" 同形（曾因把它当成一个命令名而 command not found）
THEOS="$stub/theos" POX_CLANG="$tc/clang -Qunused-arguments" POX_LIPO="$tc/lipo" POX_SDK="$theos_real/sdks/iPhoneOS16.5.sdk" \
POX_EXTRA_CFLAGS="-include $stub/uikit26.h -Wno-deprecated-declarations" \
POX_EXTRA_LDFLAGS="--ld-path=$tc/ld" \
bash "$root/tools/manual-build.sh" "$stub/out" 2>&1 | grep -v "^wsl\|localhost" | grep -i "error\|warning: .*\(PO\|unused\)\|manual-build\|个源文件\|PullOverX.*\(dylib\|bundle\)\|^-\|^d" | head -60
echo "dryrun rc=${PIPESTATUS[0]}"
