#!/bin/bash
# deb 终审：control 字段 / 维护脚本换行 / 文件权限 / 全部 Mach-O 过 audit-isa.py / 哈希
# 用法: audit-deb.sh <deb> [python 解释器，缺省 python3]     需要 dpkg-deb（Windows 侧在 WSL 跑）
# 环境变量 POX_EXPECT_ARCH / POX_EXPECT_VERSION：给定则 Architecture / Version 必须一致（防打错打包方案）
# 兼容 macOS 自带 bash 3.2（CI runner 上直接跑）。
set -euo pipefail

deb="$(cd -- "$(dirname -- "$1")" && pwd -P)/$(basename -- "$1")"
py="${2:-python3}"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/pox-audit.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
fail=0

echo "== deb"
ls -l "$deb"
if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$deb" | cut -c1-64
else
    shasum -a 256 "$deb" | cut -c1-64
fi

echo "== control"
for field in Package Name Version Architecture Depends; do
    value="$(dpkg-deb -f "$deb" "$field")"
    printf '  %s: %s\n' "$field" "$value"
    case "$field" in
        Architecture) [[ -z "${POX_EXPECT_ARCH:-}" || "$value" = "$POX_EXPECT_ARCH" ]] || { echo "  [FAIL] Architecture 应为 $POX_EXPECT_ARCH"; fail=1; } ;;
        Version) [[ -z "${POX_EXPECT_VERSION:-}" || "$value" = "$POX_EXPECT_VERSION" ]] || { echo "  [FAIL] Version 应为 $POX_EXPECT_VERSION"; fail=1; } ;;
    esac
done

echo "== members"
dpkg-deb -c "$deb" | awk '{ print $1, $2, $3, $NF }' | grep -v '\.png\|\.strings\|lproj/$' || true

# dylib 与设置面板二进制必须带执行位（丢了注入器会静默跳过加载）
while IFS= read -r line; do
    mode="$(printf '%s' "$line" | cut -c1-10)"
    name="$(printf '%s' "$line" | awk '{print $NF}')"
    case "$mode" in d*) continue ;; esac
    case "$name" in
        */_CodeSignature/*) continue ;;
        *.dylib|*/PreferenceBundles/*.bundle/*)
            case "$name" in
                *.plist|*.png|*.strings|*.lproj) continue ;;
            esac
            if [ "$mode" != "-rwxr-xr-x" ]; then
                echo "  [FAIL] 执行位缺失: $mode $name"
                fail=1
            fi ;;
    esac
done < <(dpkg-deb -c "$deb")

echo "== unpack"
mkdir -p "$tmp/x"
dpkg-deb -R "$deb" "$tmp/x"
for script in "$tmp/x"/DEBIAN/*; do
    case "$(basename "$script")" in
        control|md5sums|conffiles) continue ;;
    esac
    if grep -q $'\r' "$script"; then
        echo "  [FAIL] 维护脚本带 CRLF: $(basename "$script")"
        fail=1
    fi
done

echo "== mach-o"
find "$tmp/x" -type f \( -name '*.dylib' -o -path '*/PreferenceBundles/*.bundle/*' \) \
    ! -name '*.plist' ! -name '*.png' ! -name '*.strings' | sort > "$tmp/binaries.txt"
while IFS= read -r binary; do
    if ! head -c 4 "$binary" | od -An -tx1 | grep -q 'ca fe ba be\|cf fa ed fe'; then
        echo "  跳过非 Mach-O: ${binary#$tmp/x/}"
        continue
    fi
    "$py" -I "$here/audit-isa.py" --fat "$binary" || fail=1
done < "$tmp/binaries.txt"

echo
if [ "$fail" -ne 0 ]; then
    echo "DEB AUDIT FAILED: $deb"
    exit 1
fi
echo "DEB AUDIT OK: $deb"
