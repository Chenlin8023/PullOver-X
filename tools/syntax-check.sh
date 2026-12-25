#!/bin/bash
# 本地语法自检（不产出代码）：tc19 clang -fsyntax-only。可安装产物只能走仓库 CI（Xcode，Apple 工具链）。
# 用法：wsl -d Ubuntu-22.04 -- bash /mnt/d/WorkBudy/iOS-Tweaks/PullOverX-Enhance/tools/syntax-check.sh
# 局限：本地 theos 只有 iPhoneOS16.5 SDK，直接使用 iOS 26 SDK 类型的文件（SKIP_FILES）无法在本地检查。
set -u
cd "$(dirname "$0")/.." || exit 1
C="$HOME/tc19/linux/iphone/bin/clang"
T="${THEOS:-$HOME/theos}"
S="$T/sdks/iPhoneOS16.5.sdk"
[ -d "$S" ] || S=$(ls -d "$T"/sdks/iPhoneOS*.sdk 2>/dev/null | tail -1)
[ -x "$C" ] || { echo "clang not found: $C"; exit 2; }
[ -d "$S" ] || { echo "sdk not found under $T/sdks"; ls "$T/sdks" 2>&1; exit 2; }
SKIP_FILES="QuickSwitch/POQuickSwitchMenuBackgroundView.m"
FILES=$(ls Shared/*.m Overlay/*.m QuickSwitch/*.m SceneHosting/*.m SceneHosting/*.mm Activation/*.m SpringBoard/*.m SpringBoard/*.mm 2>/dev/null)
rc=0
for f in $FILES; do
  case " $SKIP_FILES " in *" $f "*) continue;; esac
  out=$("$C" -fsyntax-only -fobjc-arc -fno-modules -target arm64-apple-ios15.0 \
      -DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1 -isysroot "$S" -I "$T/include" -I "$T/vendor/include" \
      -F "$T/vendor/lib/iphone/rootless" -F "$T/vendor/lib" \
      -Itools/syntax-stubs \
      -IShared -IOverlay -ISceneHosting -IActivation -IQuickSwitch -IPrivateInterfaces -ISpringBoard -IDiagnostics -ICamera \
      -Wno-deprecated-declarations "$f" 2>&1)
  errs=$(printf '%s\n' "$out" | grep -c "error:")
  if [ "$errs" != "0" ] || [ "${VERBOSE:-0}" != "0" ]; then
    echo "== $f ($errs errors)"
    printf '%s\n' "$out" | grep -A3 "error:" | head -30
  fi
  [ "$errs" = "0" ] || rc=1
done
echo "SYNTAX_DONE rc=$rc files=$(printf '%s\n' $FILES | wc -l)"
exit $rc
