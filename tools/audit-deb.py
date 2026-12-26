#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""deb 终审：不依赖 dpkg-deb（CI 不装 Homebrew，打包用的是 theos 自带的 dm.pl）——纯 Python 解析。

ar 容器（debian-binary / control.tar.* / data.tar.*）→ tarfile 展开：
  control 字段（POX_EXPECT_ARCH / POX_EXPECT_VERSION 环境变量给定时必须一致）
  data 成员权限（dylib 与设置面板二进制必须 0755，丢了注入器会静默跳过加载）
  维护脚本 CRLF 检查（CRLF 的脚本在设备上 dpkg 直接 ENOENT）
  全部 Mach-O 过 audit-isa.py（FAT 双切片 + arm64e isa: auth>0 plain=0）

用法: python3 -I audit-deb.py <deb>
退出码: 0 全过；1 有 FAIL。
"""
import hashlib
import io
import os
import subprocess
import sys
import tarfile
import tempfile

TOOLS_DIR = os.path.dirname(os.path.abspath(__file__))
SKIP_SUFFIX = (".plist", ".png", ".strings", ".lproj")


def read_ar(data):
    """解析 ar 容器，返回 {成员名: bytes}。"""
    if data[:8] != b"!<arch>\n":
        raise ValueError("不是 ar 容器（deb 头部错误）")
    members = {}
    pos = 8
    while pos + 60 <= len(data):
        header = data[pos:pos + 60]
        name = header[0:16].decode("ascii", "replace").strip()
        size = int(header[48:58].decode().strip())
        body = data[pos + 60:pos + 60 + size]
        members[name] = body
        pos += 60 + size
        if size % 2:
            pos += 1
    return members


def open_tar(body):
    if body[:2] == b"\x1f\x8b":
        mode = "r:gz"
    elif body[:6] == b"\xfd7zXZ\x00":
        mode = "r:xz"
    elif body[:3] == b"BZh":
        mode = "r:bz2"
    else:
        raise ValueError("不认识的压缩格式（只支持 gzip/xz/bzip2，检查 THEOS_PLATFORM_DEB_COMPRESSION_TYPE）")
    return tarfile.open(fileobj=io.BytesIO(body), mode=mode)


def mode_str(info):
    bits = info.mode
    text = ""
    for shift, letter in ((6, "rwx"), (3, "rwx"), (0, "rwx")):
        chunk = (bits >> shift) & 7
        text += "".join(letter[i] if chunk & (4 >> i) else "-" for i in range(3))
    return ("d" if info.isdir() else "-") + text


def member_is_binary(path):
    name = path.strip("./")
    if "/_CodeSignature/" in path or name.endswith(SKIP_SUFFIX):
        return False
    return name.endswith(".dylib") or "/PreferenceBundles/" in name


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    deb = sys.argv[1]
    fail = []

    with open(deb, "rb") as handle:
        raw = handle.read()
    print("== deb")
    print("  %d bytes" % len(raw))
    print("  sha256 " + hashlib.sha256(raw).hexdigest()[:64])
    try:
        members = read_ar(raw)
    except ValueError as error:
        print("  [FAIL] %s" % error)
        return 1

    if members.get("debian-binary", b"").strip() != b"2.0":
        fail.append("debian-binary 成员不是 2.0（deb 格式版本）")

    print("== control")
    control_fields = {}
    if "control.tar.gz" not in members and not any(name.startswith("control.tar") for name in members):
        fail.append("ar 里没有 control.tar.* 成员")
    else:
        control_name = next(name for name in members if name.startswith("control.tar"))
        with open_tar(members[control_name]) as tar:
            for info in tar.getmembers():
                if info.name.endswith("/control") or info.name == "control":
                    text = tar.extractfile(info).read().decode("utf-8", "replace")
                    for line in text.splitlines():
                        if ":" in line:
                            key, _, value = line.partition(":")
                            control_fields[key.strip().lower()] = value.strip()
                base = info.name.split("/")[-1]
                if base in ("control", "md5sums", "conffiles", ""):
                    continue
                script = tar.extractfile(info)
                if script and b"\r\n" in script.read():
                    fail.append("维护脚本带 CRLF: %s" % base)
    for field in ("Package", "Name", "Version", "Architecture", "Depends"):
        value = control_fields.get(field.lower(), "?")
        print("  %s: %s" % (field, value))
        expected = os.environ.get("POX_EXPECT_%s" % field.upper())
        if expected and value != expected:
            fail.append("%s 应为 %s（实际 %s）" % (field, expected, value))

    print("== members")
    if not any(name.startswith("data.tar") for name in members):
        fail.append("ar 里没有 data.tar.* 成员")
    else:
        data_name = next(name for name in members if name.startswith("data.tar"))
        tmp = tempfile.mkdtemp(prefix="pox-audit.")
        with open_tar(members[data_name]) as tar:
            binaries = []
            for info in tar.getmembers():
                if member_is_binary(info.name):
                    binaries.append(info)
                if info.name.endswith(SKIP_SUFFIX) or info.name.endswith(".lproj/") \
                        or "/_CodeSignature/" in info.name:
                    continue
                owner = "%s/%s" % (info.uname or info.uid, info.gname or info.gid)
                print("  %s %s %d %s" % (mode_str(info), owner, info.size, info.name))
            for info in binaries:
                if info.isdir():
                    continue
                if info.mode & 0o777 != 0o755:
                    fail.append("执行位缺失: %03o %s" % (info.mode & 0o777, info.name))
                if hasattr(tarfile, "data_filter"):   # Python 3.11.4+；老版本没有 filter 参数
                    tar.extract(info, path=tmp, filter="data")
                else:
                    tar.extract(info, path=tmp)

        print("== mach-o")
        found = False
        for root, _dirs, files in os.walk(tmp):
            for name in sorted(files):
                path = os.path.join(root, name)
                with open(path, "rb") as handle:
                    magic = handle.read(4)
                if magic not in (b"\xca\xfe\xba\xbe", b"\xcf\xfa\xed\xfe"):
                    print("  跳过非 Mach-O: %s" % os.path.relpath(path, tmp))
                    continue
                found = True
                result = subprocess.run(
                    [sys.executable, "-I", os.path.join(TOOLS_DIR, "audit-isa.py"), "--fat", path],
                    capture_output=True, text=True)
                print(result.stdout, end="")
                if result.returncode != 0:
                    fail.append("audit-isa 未通过: %s" % os.path.relpath(path, tmp))
                if result.stderr.strip():
                    print(result.stderr, end="", file=sys.stderr)
        if not found:
            fail.append("deb 里没有 Mach-O 产物")

    print()
    if fail:
        print("DEB AUDIT FAILED x%d:" % len(fail))
        for line in fail[:30]:
            print("  " + line)
        return 1
    print("DEB AUDIT OK: %s" % deb)
    return 0


if __name__ == "__main__":
    sys.exit(main())
