#!/bin/bash
# 本地语法自检（不产出代码）：tc19 clang -fsyntax-only。可安装产物只能走仓库 CI（Xcode，Apple 工具链）。
# 文件表取自工程文件（三个 target 的 compile-sources 全覆盖）——早先手工列目录，漏了 Diagnostics/ 和
# Preferences/，结果 POHostDiagnostics.mm 的 5 个编译错误本地没查出来。
# 更强的检查是 tools/dryrun-wsl.sh（真编译 + 链接，带 -fmodules，更接近 Xcode）。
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
PROJECT=PullOverX.xcodeproj/project.xcproj
FILES=$(for m in PullOverX/compile-sources PullOverXCamera/compile-sources PullOverXPreferences/compile-sources; do
          python3 -I tools/project-files.py "$PROJECT" "$m"; done | sort -u)
INCLUDES=$(for d in $(python3 -I tools/project-files.py "$PROJECT" --dirs); do printf -- '-I%s ' "$d"; done)
# AltList 公开头不在 theos 里（CI 由 ci-setup-theos.sh 现拷）；本地有副本就按 <AltList/...> 的形式挂上
ALTLIST=../analysis/pulloverx-2.0.1/_altlist-headers
if [ -d "$ALTLIST" ]; then
    alt_root="$(mktemp -d "${TMPDIR:-/tmp}/pox-syntax.XXXXXX")"
    ln -s "$(cd "$ALTLIST" && pwd -P)" "$alt_root/AltList"
    trap 'rm -rf -- "$alt_root"' EXIT
    INCLUDES="$INCLUDES -I$alt_root"
fi
rc=0
total=0
for f in $FILES; do
  total=$((total + 1))
  case " $SKIP_FILES " in *" $f "*) continue;; esac
  out=$("$C" -fsyntax-only -fobjc-arc -fno-modules -target arm64-apple-ios15.0 \
      -DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1 -isysroot "$S" -I "$T/include" -I "$T/vendor/include" \
      -F "$T/vendor/lib/iphone/rootless" -F "$T/vendor/lib" \
      -Itools/syntax-stubs $INCLUDES \
      -Wno-deprecated-declarations "$f" 2>&1)
  errs=$(printf '%s\n' "$out" | grep -c "error:")
  if [ "$errs" != "0" ] || [ "${VERBOSE:-0}" != "0" ]; then
    echo "== $f ($errs errors)"
    printf '%s\n' "$out" | grep -A3 "error:" | head -30
  fi
  [ "$errs" = "0" ] || rc=1
done
echo "SYNTAX_DONE rc=$rc files=$total"
exit $rc
